//! The process-wide test hooks at ~/.reirin/test.json. This file is not a
//! settings layer. Its absence leaves product behavior unchanged.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const test_env = @import("../shared/test_env.zig");

pub const TestConfig = struct {
    /// Suppress the provider picker when a draft has no selected provider.
    skip_onboarding: ?bool = null,
    /// Use the profile file instead of the system Keychain for MCP credentials.
    disable_keychain: ?bool = null,
    /// Replace the models.dev metadata endpoint for the process.
    models_dev_url: ?[]const u8 = null,
    /// Replace the nightly release origin without relaxing update validation.
    update_base_url: ?[]const u8 = null,
    /// Disable automatic checks without disabling explicit update commands.
    no_update_check: ?bool = null,
    /// Select the initial MCP discovery protocol for transport tests.
    mcp_protocol_version: ?[]const u8 = null,
    /// Automate OAuth authorization for loopback MCP fixtures only.
    mcp_auth_automate: ?bool = null,
    /// Override the terminal host's idle grace.
    terminal_host_idle_ms: ?u64 = null,
    /// Advertise a different minimum terminal protocol version.
    terminal_host_protocol_min: ?u16 = null,
    /// Advertise a different current terminal protocol version.
    terminal_host_protocol_current: ?u16 = null,
    /// Override the terminal host's advertised capability bitset.
    terminal_host_protocol_capabilities: ?u64 = null,
    /// Choose the terminal authority fixture operation.
    terminal_authority_fixture: ?[]const u8 = null,
    /// Use the compatibility principal in the terminal authority fixture.
    terminal_authority_fixture_compat: ?bool = null,
    /// Identify the session for the terminal authority fixture.
    terminal_authority_session_id: ?[]const u8 = null,
    /// Choose the terminal capability fixture operation.
    terminal_capability_fixture: ?[]const u8 = null,
    /// Fail process-token lookup in the terminal fixture host.
    terminal_fixture_fail_process_token: ?bool = null,
    /// Choose the terminal outcome fixture operation.
    terminal_outcome_fixture: ?[]const u8 = null,
    /// Fail terminal host accept once this file exists.
    terminal_test_accept_failure_path: ?[]const u8 = null,
    /// Delay asynchronous terminal backend cleanup.
    terminal_test_backend_cleanup_delay_ms: ?u64 = null,
    /// Delay commitment of a terminal command startup boundary.
    terminal_test_command_boundary_delay_ms: ?u64 = null,
    /// Fail terminal cancellation open before allocating a session.
    terminal_test_fail_cancellation_open: ?bool = null,
    /// Select a terminal signal operation stage to fail.
    terminal_test_fail_signal_stage: ?[]const u8 = null,
    /// Fail tmux cleanup after durable close commitment.
    terminal_test_fail_tmux_close_cleanup: ?bool = null,
    /// Select the request to fail at the configured terminal host failure point.
    terminal_test_host_failure_correlation: ?u64 = null,
    /// Select a terminal host request failure point.
    terminal_test_host_failure_point: ?[]const u8 = null,
    /// Delay terminal host identity removal during idle retirement.
    terminal_test_idle_exit_delay_ms: ?u64 = null,
    /// Stop terminal close after durable commitment and before backend cleanup.
    terminal_test_interrupt_close_after_commit: ?bool = null,
    /// File prefix for the terminal ordered-request barrier.
    terminal_test_order_barrier: ?[]const u8 = null,
    /// First request held at the terminal ordered-request barrier.
    terminal_test_order_hold_correlation: ?u64 = null,
    /// Second request held at the terminal ordered-request barrier.
    terminal_test_order_hold_correlation_2: ?u64 = null,
    /// Delay terminal host startup recovery.
    terminal_test_startup_recovery_delay_ms: ?u64 = null,
    /// Fail terminal host startup recovery.
    terminal_test_startup_recovery_failure: ?bool = null,
    /// Select a failure mode for tmux pane capture.
    terminal_test_tmux_capture_failure: ?[]const u8 = null,
    /// Shorten the deadline for tmux peer operations.
    terminal_test_tmux_deadline_ms: ?i64 = null,
    /// Fail tmux helper group kill to exercise single-child termination.
    terminal_test_tmux_group_kill_failure: ?bool = null,
    /// Select a tmux fixture marker failure mode.
    terminal_test_tmux_marker_failure: ?[]const u8 = null,
    /// Delay release of a prepared tmux backend.
    terminal_test_tmux_prepared_release_delay_ms: ?u64 = null,
    /// Select a failure stage during tmux recovery.
    terminal_test_tmux_recovery_failure: ?[]const u8 = null,
    /// Restrict the injected tmux recovery failure to this session.
    terminal_test_tmux_recovery_session_id: ?[]const u8 = null,
    /// Select a failure mode for the tmux resize checkpoint.
    terminal_test_tmux_resize_checkpoint_failure: ?[]const u8 = null,
    /// Delay handling of the tmux shell-ready event by the host.
    terminal_test_tmux_shell_ready_host_delay_ms: ?u64 = null,
    /// Fail assignment of the tmux helper's foreground process group.
    terminal_test_tmux_tcsetpgrp_failure: ?bool = null,
    /// Create this file before a leased terminal write.
    terminal_test_write_barrier_path: ?[]const u8 = null,
    /// Delay a leased terminal write.
    terminal_test_write_delay_ms: ?u64 = null,
    /// Report an indeterminate command status after the child exits.
    command_test_indeterminate_after_exit: ?bool = null,
    /// Report incomplete command output after the child exits.
    command_test_output_incomplete_after_exit: ?bool = null,
    /// Shorten the configured-provider stream idle timeout.
    test_stream_idle_ms: ?i64 = null,
    /// Write terminal UI frame sidecars to this directory.
    ui_observe_dir: ?[]const u8 = null,
    /// Override the daemon idle grace.
    daemon_idle_ms: ?i64 = null,
    /// Exit if the product attempts a durable mutation.
    fail_on_durable_mutation: ?bool = null,
    /// Signal that the ACP prompt has reached its terminal boundary.
    e2e_acp_prompt_terminal_ready: ?[]const u8 = null,
    /// Signal that the ACP daemon has reached prompt reap.
    e2e_acp_prompt_reap_ready: ?[]const u8 = null,
    /// Hold the ACP prompt race fixture until this file exists.
    e2e_acp_prompt_release: ?[]const u8 = null,
    /// Additional absolute allowed symlink roots for skill discovery tests.
    skill_symlink_authorities: ?[]const []const u8 = null,
    /// Expected HOME marker in the background capture unit fixture.
    background_test: ?[]const u8 = null,
};

const defaults: TestConfig = .{};
const max_file_bytes = 64 * 1024;
var mutex: std.Io.Mutex = .init;
var published: std.atomic.Value(?*const TestConfig) = .init(null);
var config: TestConfig = undefined;
var test_override: std.atomic.Value(?*const TestConfig) = .init(null);

/// Returns an immutable snapshot on first use, or exits with a diagnostic if
/// the file cannot be read or parsed. Zig tests never inspect the process HOME.
pub fn get() *const TestConfig {
    if (comptime builtin.is_test) return test_override.load(.acquire) orelse &defaults;
    if (published.load(.acquire)) |value| return value;
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (published.load(.monotonic)) |value| return value;

    // A session's captured environment must not choose the process snapshot.
    if (io_mod.getenvProcess("HOME")) |home| {
        // A cancelled worker must not turn a valid file into a fatal read error.
        const cancel_protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(cancel_protection);
        // Parsed strings and their backing storage live for the process.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        config = load(arena.allocator(), home) catch |err| {
            std.debug.print("reirin: cannot load ~/.reirin/test.json: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        published.store(&config, .release);
        return &config;
    }
    published.store(&defaults, .release);
    return &defaults;
}

/// Installs a process-wide override. The borrowed value and its strings must
/// remain immutable and alive until all test workers have stopped using them.
pub fn setForTest(value: *const TestConfig) void {
    if (comptime !builtin.is_test) @compileError("setForTest is test-only");
    test_override.store(value, .release);
}

/// Clears a test's override, restoring the all-null defaults.
pub fn restoreForTest() void {
    if (comptime !builtin.is_test) @compileError("restoreForTest is test-only");
    test_override.store(null, .release);
}

/// The caller's arena owns the JSON bytes and any decoded strings.
fn load(alloc: std.mem.Allocator, home: []const u8) !TestConfig {
    if (home.len == 0) return .{};
    var path_storage = std.heap.stackFallback(std.Io.Dir.max_path_bytes, alloc);
    const path_alloc = path_storage.get();
    const path = try profile_paths.testConfigPath(path_alloc, home);
    defer path_alloc.free(path);

    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &file, max_file_bytes);
    return std.json.parseFromSliceLeaky(TestConfig, alloc, bytes, .{}) catch |err| switch (err) {
        error.UnknownField => error.UnknownTestConfigField,
        else => err,
    };
}

test "test config uses defaults when the profile file is absent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    try std.testing.expectEqualDeep(TestConfig{}, try load(alloc, home));
}

test "test config rejects unrecognized hook names" {
    try std.testing.expectError(error.UnknownTestConfigField, loadFixture(
        \\{"disable_keychain": true, "skip_onbordng": true}
    ));
}

test "test config rejects malformed syntax, wrong types and duplicate hooks" {
    try std.testing.expectError(error.UnexpectedEndOfInput, loadFixture("{"));
    try std.testing.expectError(error.UnexpectedToken, loadFixture(
        \\{"no_update_check": "true"}
    ));
    try std.testing.expectError(error.DuplicateField, loadFixture(
        \\{"skip_onboarding": true, "skip_onboarding": false}
    ));
}

fn loadFixture(json: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    try test_env.writeTempFile(&tmp, ".reirin/test.json", json);
    _ = try load(alloc, home);
}

test "test config loads the typed hooks from the profile" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    try test_env.writeTempFile(&tmp, ".reirin/test.json",
        \\{"skip_onboarding":true,"disable_keychain":false,"no_update_check":true,
        \\ "models_dev_url":"http://localhost/metadata","update_base_url":"https://update.example"}
    );
    try std.testing.expectEqualDeep(TestConfig{
        .skip_onboarding = true,
        .disable_keychain = false,
        .no_update_check = true,
        .models_dev_url = "http://localhost/metadata",
        .update_base_url = "https://update.example",
    }, try load(alloc, home));
}

test "test config override is visible until restored" {
    const override: TestConfig = .{ .no_update_check = true };
    {
        setForTest(&override);
        defer restoreForTest();
        try std.testing.expectEqual(@as(?bool, true), get().no_update_check);
    }
    try std.testing.expectEqualDeep(TestConfig{}, get().*);
}
