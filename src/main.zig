const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("core/shared/io.zig");
const http_proxy = @import("http_proxy");

pub const panic = if (host_target.is_wasm)
    @import("core/hosts/wasm_panic.zig").panic
else
    std.debug.FullPanic(telemetry.panicHandler);

var process_startup_ms: i64 = 0;
var startup_recorded = false;

pub fn recordStartupTelemetry() void {
    if (process_startup_ms == 0 or startup_recorded) return;
    startup_recorded = true;
    telemetry.observe("reirin.process.startup", .{}, @floatFromInt(@max(0, io_mod.milliTimestamp() - process_startup_ms)), "ms", .{});
}

const credentials = @import("core/auth/credentials.zig");
const models_dev = @import("core/providers/models_dev.zig");
const app_entry_runtime = @import("core/app/app_entry_runtime.zig");
const DebugOptions = @import("core/app/debug_options.zig").DebugOptions;
const acp_runner = @import("core/cli/acp_runner.zig");
const context_contract = @import("core/workspace/context_contract.zig");
const agent_steps = @import("core/config/agent_steps.zig");
const prompt_policy = @import("core/config/prompt_policy.zig");
const i18n = @import("core/i18n/i18n.zig");
const app_runtime_messages = @import("core/i18n/messages/app_runtime.zig");
const builtin_commands = @import("builtins/commands.zig");
const command_specs = @import("core/slash_commands/command_specs.zig");
const builtin_context = @import("builtins/context.zig");
const builtin_providers = @import("builtins/providers.zig");
const provider_set = @import("core/providers/provider_set.zig");
const builtin_mcp = @import("builtins/mcp.zig");
const builtin_modes = @import("builtins/modes.zig");
const builtin_skills = @import("builtins/skills.zig");
const host_target = @import("core/hosts/target.zig");
const telemetry = @import("core/telemetry/telemetry.zig");
const self_update = @import("core/update/update.zig");
const cli_surface = @import("core/cli/cli_surface.zig");
const command_runner = @import("core/execution/command_runner.zig");
const detached_process = @import("core/execution/detached_process.zig");
const shell_process_provider = @import("tools/shell/process_provider.zig");
const process_provider = @import("core/execution/process_provider.zig");
const terminal_host = @import("core/terminal/host.zig");
const terminal_native_session = @import("core/terminal/native_session.zig");
const terminal_tmux_session = @import("core/terminal/tmux_session.zig");
const builtin_tools = @import("builtins/tools.zig");
const url_opener = @import("core/hosts/url_opener.zig");

const Allocator = std.mem.Allocator;
const RawEnviron = io_mod.RawEnviron;
const StartupEnviron = if (builtin.os.tag == .windows) *const std.process.Environ.Map else RawEnviron;

const default_max_agent_steps: usize = agent_steps.default_max_agent_steps;
const max_list_entries: usize = 100;
const max_read_file_bytes: usize = 50 * 1024;
const max_read_file_lines: usize = 400;
const max_read_file_line_len: usize = 2000;
const max_command_output_bytes: usize = 64 * 1024;
const ignored_list_entries = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "node_modules",
    ".next",
    "dist",
    "build",
    "coverage",
};

const default_context_registry = context_contract.Registry{ .default_provider = builtin_context.provider };
const App = @import("core/app/daemon_app.zig").App;

comptime {
    if (!builtin.is_test and !host_target.is_wasm) {
        @export(&main, .{ .name = "main" });
    }
}

pub fn runWasmTerminal(init: std.process.Init) !void {
    if (comptime !host_target.is_wasm or build_options.wasm_surface != .term) {
        @compileError("runWasmTerminal requires -Dwasm-surface=term");
    }
    io_mod.setIo(init.io);
    io_mod.setEnvironMap(init.environ_map);
    http_proxy.getenv = io_mod.getenv;
    const alloc = std.heap.c_allocator;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args.deinit();
    _ = args.skip();
    var cli_args: std.ArrayList([:0]const u8) = .empty;
    defer cli_args.deinit(alloc);
    var inputs: @import("core/host/restricted.zig").WasmInputs = .{};
    while (args.next()) |arg| {
        if (cli_args.items.len == 0 and try inputs.consume(arg)) continue;
        try cli_args.append(alloc, arg);
    }
    const debug = try DebugOptions.parse(cli_args.items);
    telemetry.configureDebug(debug.options);

    const parsed = try cli_surface.parseInteractiveLaunch(
        alloc,
        debug.args,
        builtin_commands.top_level_registry,
    );
    var launch = switch (parsed) {
        .interactive => |value| value,
        .noninteractive => |value| {
            var noninteractive = value;
            defer noninteractive.deinit(alloc);
            return error.WasmTerminalInteractiveLaunchRequired;
        },
    };
    launch.debug_options = debug.options;
    defer launch.deinit(alloc);
    var owner = @import("restricted_host.zig").Owner.init(alloc);
    owner.inputs = inputs;
    defer owner.deinit();
    var app = try App.init_with_backend(alloc, &launch, owner.backend(), inputs.provider_settings);
    defer app.deinit();
    owner.setPulse(&app, App.cooperativeTransportPulse);
    try app.run();
}

pub fn main(c_argc: c_int, c_argv: [*][*:0]c_char, c_envp: [*:null]?[*:0]c_char) callconv(.c) c_int {
    mainC(c_argc, c_argv, c_envp) catch return 1;
    return 0;
}

fn mainC(c_argc: c_int, c_argv: [*][*:0]c_char, c_envp: [*:null]?[*:0]c_char) !void {
    // Like std.start, bypass the Windows CRT's lossy narrow argv/envp.
    // The iterator and map remain alive for every borrowed startup value.
    var windows_environ = if (comptime builtin.os.tag == .windows)
        try std.process.Environ.createMap(.{ .block = .global }, processAllocator())
    else {};
    defer if (comptime builtin.os.tag == .windows) windows_environ.deinit();
    const environ: StartupEnviron = if (comptime builtin.os.tag == .windows) &windows_environ else @ptrCast(c_envp);
    if (comptime builtin.os.tag == .windows) {
        setStartupEnviron(environ);
        // Removes `.old` executables a finished self-update left behind.
        self_update.cleanupOld(processAllocator());
    }

    var windows_args = if (comptime builtin.os.tag == .windows)
        try std.process.Args.Iterator.initAllocator(argsFromRaw(&.{}), processAllocator())
    else {};
    defer if (comptime builtin.os.tag == .windows) windows_args.deinit();
    var windows_arg_list = if (comptime builtin.os.tag == .windows) std.ArrayList([*:0]const u8).empty else {};
    defer if (comptime builtin.os.tag == .windows) windows_arg_list.deinit(processAllocator());
    const raw_args = if (comptime builtin.os.tag == .windows) args: {
        while (windows_args.next()) |arg| try windows_arg_list.append(processAllocator(), arg.ptr);
        break :args windows_arg_list.items;
    } else rawArgs(c_argc, c_argv);

    if (comptime terminal_host.isSupported()) {
        if (terminal_tmux_session.isCaptureModeRaw(raw_args)) {
            setStartupEnviron(environ);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), .{
                .argv0 = .init(process_args),
                .environ = .{ .block = environBlockFromStartup(environ) },
            });
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            try terminal_tmux_session.runCapture(raw_args);
            return;
        }
        if (terminal_native_session.isControlModeRaw(raw_args)) {
            setStartupEnviron(environ);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), .{
                .argv0 = .init(process_args),
                .environ = .{ .block = environBlockFromStartup(environ) },
            });
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            try terminal_native_session.runControlMarker(raw_args);
            return;
        }
        if (terminal_native_session.isLauncherModeRaw(raw_args)) {
            setStartupEnviron(environ);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), .{
                .argv0 = .init(process_args),
                .environ = .{ .block = environBlockFromStartup(environ) },
            });
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            try terminal_native_session.runLauncher(processAllocator());
            return;
        }
    }

    var cli_arg_buf: [64][:0]const u8 = undefined;
    const raw_cli_args = if (raw_args.len <= 1) cli_arg_buf[0..0] else try cliArgsFromRaw(raw_args, &cli_arg_buf);
    defer if (raw_cli_args.len > cli_arg_buf.len) processAllocator().free(raw_cli_args);
    const auth = parseAuthModeArgs(raw_cli_args) catch {
        try writeStderrFast(i18n.cli.text(startupLocaleFromEnvironment(environ), .main_auth_mode_invalid));
        exitFast(1);
    };
    const parsed = DebugOptions.parse(auth.args) catch |err| {
        try writeStderrFast(switch (err) {
            error.InvalidLogLevel => "reirin: --log-level expects debug, info, warn, or error\n",
            error.InvalidSyncUpdates => "reirin: --sync-updates expects on or off\n",
            error.InvalidTsp => "reirin: --tsp expects on or off\n",
            error.MissingDebugFlagValue => "reirin: missing value for debugging flag\n",
            error.UnexpectedDebugFlagValue => "reirin: boolean debugging flags do not take a value\n",
        });
        exitFast(1);
    };
    const cli_args = parsed.args;
    telemetry.configureDebug(parsed.options);
    if (comptime terminal_host.isSupported()) {
        if (terminal_tmux_session.isLauncherMode(cli_args)) {
            setStartupEnviron(environ);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), .{
                .argv0 = .init(process_args),
                .environ = .{ .block = environBlockFromStartup(environ) },
            });
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            try terminal_tmux_session.runLauncher(
                processAllocator(),
                shell_process_provider.provider,
                cli_args[1],
            );
            return;
        }
        if (terminal_host.isInternalMode(cli_args)) {
            setStartupEnviron(environ);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), .{
                .argv0 = .init(process_args),
                .environ = .{ .block = environBlockFromStartup(environ) },
            });
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            defer telemetry.shutdown();
            try terminal_host.run(
                processAllocator(),
                try terminal_host.Config.withTestOverrides(
                    shell_process_provider.provider,
                ),
            );
            return;
        }
    }
    if (parsed.options.bench and cli_args.len == 0) {
        switch (cli_surface.parse(builtin_commands.top_level_registry, &.{})) {
            .interactive => exitFast(0),
            else => exitFast(1),
        }
    }
    if (command_runner.isForegroundSessionInvocation(cli_args)) {
        setStartupEnviron(environ);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), .{
            .argv0 = .init(process_args),
            .environ = .{ .block = environBlockFromStartup(environ) },
        });
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        try command_runner.runForegroundSessionBootstrap(cli_args);
        return;
    }
    if (detached_process.isInvocation(cli_args)) {
        setStartupEnviron(environ);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), .{
            .argv0 = .init(process_args),
            .environ = .{ .block = environBlockFromStartup(environ) },
        });
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        try detached_process.runBootstrap(cli_args);
        return;
    }
    if (cli_args.len > 0 and isTopLevelHelp(cli_args)) {
        try writeTopLevelHelpFast(environ);
        exitFast(0);
    }
    try runNonBenchmark(raw_args, environ, cli_args, parsed.options, auth.mode);
}

fn parseAuthModeArgs(args: [][:0]const u8) !struct { mode: credentials.AuthMode, args: [][:0]const u8 } {
    const flag = "--auth-mode";
    var mode: credentials.AuthMode = .local;
    var write_index: usize = 0;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) {
            const tail = args[index..];
            std.mem.copyForwards([:0]const u8, args[write_index..][0..tail.len], tail);
            write_index += tail.len;
            break;
        }
        if (std.mem.eql(u8, arg, flag)) {
            index += 1;
            if (index == args.len) return error.InvalidAuthMode;
            mode = try credentials.parseAuthMode(args[index]);
        } else if (std.mem.startsWith(u8, arg, flag ++ "=")) {
            mode = try credentials.parseAuthMode(arg[flag.len + 1 ..]);
        } else {
            args[write_index] = arg;
            write_index += 1;
        }
    }
    return .{ .mode = mode, .args = args[0..write_index] };
}

fn startupLocaleFromEnvironment(environ: StartupEnviron) i18n.Locale {
    return i18n.resolve_environment(.auto, startupEnvValue(environ, "LC_ALL"), startupEnvValue(environ, "LC_MESSAGES"), startupEnvValue(environ, "LANG"));
}

test "i18n fast help resolves startup environment locale precedence" {
    const cases = [_]struct {
        entries: [:null]const ?[*:0]const u8,
        locale: i18n.Locale,
    }{
        .{ .entries = &.{ "LC_ALL=zh_CN.UTF-8", "LC_MESSAGES=ja_JP.UTF-8" }, .locale = .zh },
        .{ .entries = &.{ "LC_ALL=", "LC_MESSAGES=ja_JP.UTF-8", "LANG=zh_CN.UTF-8" }, .locale = .ja },
        .{ .entries = &.{"LANG=ja_JP.UTF-8"}, .locale = .ja },
        .{ .entries = &.{}, .locale = .en },
    };
    for (cases) |case| {
        var map = std.process.Environ.Map.init(std.testing.allocator);
        defer map.deinit();
        try map.putPosixBlock(.{ .slice = @ptrCast(case.entries) });
        const environ: StartupEnviron = if (builtin.os.tag == .windows) &map else case.entries.ptr;
        try std.testing.expectEqual(case.locale, startupLocaleFromEnvironment(environ));
    }
}

fn writeTopLevelHelpFast(environ: StartupEnviron) !void {
    const columns = topLevelHelpColumns(environ);
    const style = topLevelHelpStyle(environ);
    var registry = builtin_commands.top_level_registry;
    registry.locale = startupLocaleFromEnvironment(environ);
    var buffer: [builtin_commands.top_level_help_fast_buffer_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const text = try command_specs.renderTopLevelHelpWithStyle(
        fixed.allocator(),
        registry,
        columns,
        build_options.version,
        style,
    );
    try writeStdoutFast(text);
}

/// Keep glibc's dynamic mmap threshold from rising across multi-MiB turn and
/// checkpoint buffers and cap arena proliferation so freed slabs return to the
/// OS via munmap instead of staying resident in brk.
fn tuneLinuxGlibcAllocator() void {
    const glibc = struct {
        extern "c" fn mallopt(param: c_int, value: c_int) c_int;
    };
    const m_trim_threshold = -1;
    const m_mmap_threshold = -3;
    const m_arena_max = -8;
    _ = glibc.mallopt(m_arena_max, 2);
    _ = glibc.mallopt(m_mmap_threshold, 128 * 1024);
    _ = glibc.mallopt(m_trim_threshold, 128 * 1024);
}

fn runNonBenchmark(raw_args: []const [*:0]const u8, environ: StartupEnviron, cli_args: []const [:0]const u8, debug_options: DebugOptions, auth_mode: credentials.AuthMode) !void {
    if (comptime builtin.os.tag == .linux and builtin.abi.isGnu() and builtin.link_libc) {
        tuneLinuxGlibcAllocator();
    }
    setStartupEnviron(environ);
    cli_surface.configureTelemetry(cli_args, builtin_commands.top_level_registry);
    process_startup_ms = io_mod.milliTimestamp();

    const alloc = processAllocator();
    var cfg = if (cli_args.len == 0)
        emptyEntryConfig(auth_mode)
    else if (needsFullEntryConfig(cli_args))
        fullEntryConfig(auth_mode)
    else
        localEntryConfig(auth_mode);
    cfg.debug_options = debug_options;

    var early_threaded: ?std.Io.Threaded = null;
    defer if (early_threaded) |*threaded| threaded.deinit();
    if (needsEarlyThreadedIo(cli_args)) {
        const env_block = environBlockFromStartup(environ);
        const process_args = argsFromRaw(raw_args);
        early_threaded = std.Io.Threaded.init(alloc, .{
            .argv0 = .init(process_args),
            .environ = .{ .block = env_block },
        });
        if (early_threaded) |*threaded| io_mod.setIo(threaded.io());
        // Conversation entry points warm the models.dev catalog off-thread;
        // the first turn may run before it lands, later lookups see it.
        if (needsFullEntryConfig(cli_args)) models_dev.ensureLoadedAsync();
    }

    const before = try app_entry_runtime.runBeforeInteractive(alloc, cli_args, cfg);
    switch (before) {
        .interactive => |launch| {
            const env_block = environBlockFromStartup(environ);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(alloc, .{
                .argv0 = .init(process_args),
                .environ = .{ .block = env_block },
            });
            io_mod.setIo(threaded.io());
            var owned_launch = launch;
            var app = App.init(alloc, &owned_launch) catch |err| {
                reportInteractiveError(i18n.resolve(owned_launch.modifiers.language_override orelse .auto), err);
                exitFast(1);
            };
            app.run() catch |err| {
                telemetry.log(.err, "app", .{}, "interactive_run_failed err={s}", .{@errorName(err)});
                const locale = app.locale;
                app.deinit();
                reportInteractiveError(locale, err);
                exitFast(if (err == error.TerminalTooSmall) 0 else 1);
            };
            app.deinit();
            exitFast(0);
        },
        .returned => exitFast(0),
        .exit => |code| exitFast(code),
    }
}

fn reportInteractiveError(locale: i18n.Locale, err: anyerror) void {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    switch (err) {
        error.NotATerminal => writer.writeAll(app_runtime_messages.text(locale, .requires_tty)) catch return,
        error.TerminalTooSmall => writer.writeAll(app_runtime_messages.text(locale, .terminal_too_small)) catch return,
        // The daemon client already wrote the attach refusal to stderr.
        error.DaemonAttachFailed => return,
        else => i18n.cli.format(&writer, locale, .interactive_failed, .{@errorName(err)}) catch return,
    }
    std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), writer.buffered()) catch {};
}

fn rawArgs(c_argc: c_int, c_argv: [*][*:0]c_char) []const [*:0]const u8 {
    const argc: usize = @intCast(c_argc);
    const argv: [*][*:0]const u8 = @ptrCast(c_argv);
    return argv[0..argc];
}

fn argsFromRaw(raw_args: []const [*:0]const u8) std.process.Args {
    if (comptime builtin.os.tag == .windows) {
        return .{ .vector = std.os.windows.peb().ProcessParameters.CommandLine.slice() };
    }
    return .{ .vector = raw_args };
}

fn environBlockFromStartup(environ: StartupEnviron) std.process.Environ.Block {
    if (comptime builtin.os.tag == .windows) return .global;
    var count: usize = 0;
    while (environ[count] != null) : (count += 1) {}
    return .{ .slice = environ[0..count :null] };
}

fn setStartupEnviron(environ: StartupEnviron) void {
    if (comptime builtin.os.tag == .windows) {
        io_mod.setEnvironMap(environ);
    } else {
        io_mod.setRawEnviron(environ);
    }
    http_proxy.getenv = io_mod.getenv;
}

fn startupEnvHas(environ: StartupEnviron, comptime key: []const u8) bool {
    return startupEnvValue(environ, key) != null;
}

fn startupEnvValue(environ: StartupEnviron, comptime key: []const u8) ?[]const u8 {
    if (comptime builtin.os.tag == .windows) return environ.get(key);
    @setRuntimeSafety(false);
    var i: usize = 0;
    while (environ[i]) |entry_z| : (i += 1) {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn topLevelHelpColumns(environ: StartupEnviron) usize {
    if (stdoutTerminalColumns()) |columns| return columns;
    if (startupEnvValue(environ, "COLUMNS")) |value| {
        if (parseColumnCount(value)) |columns| return columns;
    }
    if (comptime builtin.link_libc and builtin.os.tag != .windows) {
        if (std.c.getenv("COLUMNS")) |value_z| {
            if (parseColumnCount(std.mem.sliceTo(value_z, 0))) |columns| return columns;
        }
    }
    return command_specs.top_level_help_default_width;
}

fn topLevelHelpStyle(environ: StartupEnviron) command_specs.HelpStyle {
    const no_color = startupEnvHas(environ, "NO_COLOR");
    const dumb_terminal = if (startupEnvValue(environ, "TERM")) |term| std.mem.eql(u8, term, "dumb") else false;
    return if (stdoutIsTerminal() and !no_color and !dumb_terminal) .ansi else .plain;
}

fn stdoutIsTerminal() bool {
    if (comptime builtin.os.tag == .windows or !builtin.link_libc) return false;
    return std.c.isatty(std.posix.STDOUT_FILENO) != 0;
}

fn stdoutTerminalColumns() ?usize {
    if (comptime builtin.os.tag == .windows or !builtin.link_libc) return null;

    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const req: c_int = @intCast(std.c.T.IOCGWINSZ);
    const rc = std.c.ioctl(std.posix.STDOUT_FILENO, req, &ws);
    if (rc == -1 or ws.col == 0) return null;
    return @intCast(ws.col);
}

fn parseColumnCount(value: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return null;
    const columns = std.fmt.parseUnsigned(usize, trimmed, 10) catch return null;
    return if (columns == 0) null else columns;
}

// Borrows stack_buf when it fits; otherwise the caller frees the returned slice.
fn cliArgsFromRaw(raw_args: []const [*:0]const u8, stack_buf: [][:0]const u8) ![][:0]const u8 {
    @setRuntimeSafety(false);
    const cli_len = raw_args.len - 1;
    const args = if (cli_len <= stack_buf.len) stack_buf[0..cli_len] else try processAllocator().alloc([:0]const u8, cli_len);
    for (raw_args[1..], args) |arg, *dest| dest.* = std.mem.sliceTo(arg, 0);
    return args;
}

fn isTopLevelHelp(args: []const [:0]const u8) bool {
    if (args.len == 0) return false;
    return command_specs.matchesTopLevel(builtin_commands.top_level_registry, args[0], .help);
}

fn processAllocator() Allocator {
    if (comptime builtin.link_libc) return std.heap.c_allocator;
    return std.heap.page_allocator;
}

fn writeStdoutFast(text: []const u8) !void {
    @setRuntimeSafety(false);
    if (comptime builtin.os.tag != .windows) {
        var remaining = text;
        while (remaining.len > 0) {
            const written = std.c.write(std.posix.STDOUT_FILENO, remaining.ptr, remaining.len);
            if (written <= 0) return error.WriteFailed;
            remaining = remaining[@intCast(written)..];
        }
        return;
    }
    try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
}

fn writeStderrFast(text: []const u8) !void {
    @setRuntimeSafety(false);
    if (comptime builtin.os.tag != .windows) {
        var remaining = text;
        while (remaining.len > 0) {
            const written = std.c.write(std.posix.STDERR_FILENO, remaining.ptr, remaining.len);
            if (written <= 0) return error.WriteFailed;
            remaining = remaining[@intCast(written)..];
        }
        return;
    }
    try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
}

fn exitFast(code: u8) noreturn {
    builtin_providers.shutdown();
    telemetry.shutdown();
    if (comptime builtin.link_libc and builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        std.c._exit(@intCast(code));
    }
    std.process.exit(code);
}

fn needsFullEntryConfig(args: []const [:0]const u8) bool {
    const command = cli_surface.commandAfterGlobalLaunchArgs(args) orelse return false;
    return std.mem.eql(u8, command, "ask") or
        std.mem.eql(u8, command, "pr") or
        std.mem.eql(u8, command, "issue");
}

fn needsEarlyThreadedIo(args: []const [:0]const u8) bool {
    if (needsFullEntryConfig(args)) return true;
    const effective_args = cli_surface.argsAfterGlobalLaunchArgs(args);
    if (effective_args.len == 0) return false;
    const command = effective_args[0];
    if (std.mem.eql(u8, command, "mcp")) {
        if (effective_args.len < 2) return false;
        return std.mem.eql(u8, effective_args[1], "auth") or
            std.mem.eql(u8, effective_args[1], "list") or
            std.mem.eql(u8, effective_args[1], "logout");
    }
    return std.mem.eql(u8, command, "provider") or
        std.mem.eql(u8, command, "acp") or
        std.mem.eql(u8, command, "status") or
        std.mem.eql(u8, command, "update") or
        std.mem.eql(u8, command, "computer") or
        std.mem.eql(u8, command, "daemon") or
        std.mem.eql(u8, command, "remote") or
        std.mem.eql(u8, command, "doctor") or
        std.mem.eql(u8, command, "models");
}

test "ACP client starts threaded I/O without local product catalog warmup" {
    const args = [_][:0]const u8{"acp"};
    try std.testing.expect(!needsFullEntryConfig(&args));
    try std.testing.expect(needsEarlyThreadedIo(&args));
}

test "update CLI admits concurrent bounded HTTP without enabling checks on local commands" {
    try std.testing.expect(needsEarlyThreadedIo(&.{ "update", "--check", "--json" }));
    try std.testing.expect(needsEarlyThreadedIo(&.{ "--language=en", "update", "--yes" }));
    try std.testing.expect(!needsFullEntryConfig(&.{ "mcp", "list" }));
    try std.testing.expect(!needsEarlyThreadedIo(&.{"mcp"}));
    try std.testing.expect(!needsEarlyThreadedIo(&.{"help"}));
    try std.testing.expect(!needsEarlyThreadedIo(&.{"--version"}));
    try std.testing.expect(!needsEarlyThreadedIo(&.{}));
}

fn localEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    return .{
        .version = build_options.version,
        .auth_mode = auth_mode,
        .command_catalog = builtin_commands.top_level_registry,
        .default_agent_step_limit = default_max_agent_steps,
        .models_path = builtin_providers.models_path,
        .gateway_retry_count = builtin_providers.retry_count,
        .provider_set = builtin_providers.native,
        .process_provider = shell_process_provider.provider,
        .url_opener = url_opener.native_opener,
        .prompt_policy = .{ .system_prompt = "" },
        .skill_root_policy = builtin_skills.root_policy,
        .ignored_list_entries = &.{},
        .max_list_entries = 0,
        .max_read_file_bytes = 0,
        .max_read_file_lines = 0,
        .max_read_file_line_len = 0,
        .max_command_output_bytes = 0,
        .max_tool_result_bytes = 0,
        .context_registry = default_context_registry,
        .mode_registry = builtin_modes.registry,
        .tool_set = builtin_tools.advertisement_set,
        .inspect_mcp_profile_config = builtin_mcp.inspectProfileConfig,
        .inspect_mcp_local_config = builtin_mcp.inspectLocalConfig,
        .load_mcp_runtime = builtin_mcp.loadRuntime,
        .add_mcp_profile_server = builtin_mcp.addProfileServer,
        .remove_mcp_profile_server = builtin_mcp.removeProfileServer,
        .acp_runner = .{ .run_fn = runAcpServer },
    };
}

/// Conversation entry points (ask, acp, pr, issue) need the real prompt policy
/// and tool limits; every other command runs on the zeroed local config.
fn fullEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    var cfg = localEntryConfig(auth_mode);
    cfg.prompt_policy = builtin_context.prompt_policy;
    cfg.ignored_list_entries = &ignored_list_entries;
    cfg.max_list_entries = max_list_entries;
    cfg.max_read_file_bytes = max_read_file_bytes;
    cfg.max_read_file_lines = max_read_file_lines;
    cfg.max_read_file_line_len = max_read_file_line_len;
    cfg.max_command_output_bytes = max_command_output_bytes;
    cfg.max_tool_result_bytes = @import("core/tooling/tool_result_limits.zig").default_max_tool_result_bytes;
    return cfg;
}

/// No-argument launch: nothing reads model catalogs or step limits before the
/// interactive app loads its own configuration.
fn emptyEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    var cfg = localEntryConfig(auth_mode);
    cfg.default_agent_step_limit = 0;
    cfg.models_path = "";
    cfg.gateway_retry_count = 0;
    return cfg;
}

fn runAcpServer(_: ?*anyopaque, alloc: Allocator, cfg: acp_runner.Config) anyerror!void {
    return acp_runner.run(alloc, cfg);
}

comptime {
    if (builtin.is_test) _ = @import("test_discovery.zig");
}
