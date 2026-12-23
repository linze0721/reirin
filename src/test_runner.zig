//! Reirin test runner, adapted from Zig 0.16.0 lib/compiler/test_runner.zig.
//! Both --listen=- (std.zig.Server) and direct terminal execution are supported.
//! Wire every test root to the same named test_tier module and select
//! .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .server }.
//! REIRIN_TEST_REPORT is a file prefix; its parent directory must already exist.
//! Each process exclusively creates <prefix>.<pid>.json and keeps it valid after
//! every completed test, including failures. No project runtime is imported.
const builtin = @import("builtin");

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const assert = std.debug.assert;
const panic = std.debug.panic;
const fuzz_abi = std.Build.abi.fuzz;
const test_tier = @import("test_tier");

const Status = std.zig.Server.Message.TestResults.Status;
const TestResult = struct {
    name: []const u8,
    status: Status,
    ns: u64,
    skip_reason: ?test_tier.SkipReason,
};

var fast_tier: bool = false;
var slow_ms: u64 = 100;
/// A fast test may wait out preemption up to this multiple of its budget.
const wall_ceiling_factor = 5;
var report: ?Report = null;

// Report storage is separate from std.testing.allocator so reporting cannot
// conceal a test leak or retain memory after the test allocator is destroyed.
const Report = struct {
    file: Io.File,
    tests_end: u64,
    totals: struct {
        pass: usize = 0,
        fail: usize = 0,
        skip: usize = 0,
    } = .{},

    fn init(prefix: []const u8) !Report {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}.{d}.json", .{ prefix, try processId() });
        const file = try Io.Dir.cwd().createFile(runner_threaded_io, path, .{ .exclusive = true });
        errdefer file.close(runner_threaded_io);
        var buffer: [4096]u8 = undefined;
        var file_writer = file.writer(runner_threaded_io, &buffer);
        const writer = &file_writer.interface;
        try writer.print("{{\"tier\":\"{s}\",\"tests\":[", .{if (fast_tier) "fast" else "full"});
        try writer.flush();
        var result: Report = .{ .file = file, .tests_end = file_writer.pos };
        try result.writeTail(&file_writer);
        return result;
    }

    fn record(self: *Report, result: TestResult) !void {
        var buffer: [4096]u8 = undefined;
        var file_writer = self.file.writer(runner_threaded_io, &buffer);
        file_writer.pos = self.tests_end;
        const writer = &file_writer.interface;
        if (self.totals.pass + self.totals.fail + self.totals.skip != 0) try writer.writeByte(',');
        try std.json.Stringify.value(.{
            .name = result.name,
            .status = @tagName(result.status),
            .ns = result.ns,
            .skip_reason = if (result.skip_reason) |reason| @as(?[]const u8, @tagName(reason)) else null,
        }, .{}, writer);
        try writer.flush();
        self.tests_end = file_writer.pos;
        switch (result.status) {
            .pass => self.totals.pass += 1,
            .fail => self.totals.fail += 1,
            .skip => self.totals.skip += 1,
        }
        try self.writeTail(&file_writer);
    }

    fn writeTail(self: *Report, file_writer: *Io.File.Writer) !void {
        const writer = &file_writer.interface;
        try writer.writeAll("],\"totals\":");
        try std.json.Stringify.value(self.totals, .{}, writer);
        try writer.writeAll("}\n");
        try writer.flush();
        try self.file.setLength(runner_threaded_io, file_writer.pos);
    }
};

fn processId() !u64 {
    if (builtin.os.tag == .windows) return std.os.windows.GetCurrentProcessId();
    if (builtin.os.tag == .linux) return @intCast(std.os.linux.getpid());
    if (comptime @hasDecl(std.posix.system, "getpid")) return @intCast(std.posix.system.getpid());
    return error.ProcessIdUnavailable;
}

fn environmentValue(environ: std.process.Environ, comptime key: []const u8, buffer: []u8) !?[]const u8 {
    if (builtin.os.tag == .windows) {
        const value = environ.getWindows(std.unicode.wtf8ToWtf16LeStringLiteral(key)) orelse return null;
        var allocator: std.heap.FixedBufferAllocator = .init(buffer);
        return try std.unicode.wtf16LeToWtf8Alloc(allocator.allocator(), value);
    }
    if (comptime @hasDecl(std.process.Environ.Block, "view")) return environ.getPosix(key);
    var allocator: std.heap.FixedBufferAllocator = .init(buffer);
    return environ.getAlloc(allocator.allocator(), key) catch |err| switch (err) {
        error.EnvironmentVariableMissing => null,
        else => return err,
    };
}

const RunResult = struct {
    test_result: TestResult,
    failure: ?anyerror,
    leak_count: usize,
    log_err_count: usize,
};

const Attempt = struct {
    status: Status,
    failure: ?anyerror,
    ns: u64,
    cpu_ns: u64,
    leak_count: usize,
};

fn runAttempt(init: std.process.Init.Minimal, test_fn: std.builtin.TestFn) Attempt {
    testing.environ = init.environ;
    testing.allocator_instance = .{};
    testing.io_instance = .init(testing.allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    testing.log_level = .warn;
    log_err_count = 0;
    test_tier.last_skip = null;
    is_fuzz_test = false;

    const started = Io.Clock.awake.now(runner_threaded_io);
    const cpu_started = Io.Clock.cpu_process.now(runner_threaded_io);
    var failure: ?anyerror = null;
    const status: Status = if (test_fn.func()) |_| .pass else |err| s: {
        if (err == error.SkipZigTest) break :s .skip;
        failure = err;
        break :s .fail;
    };
    const elapsed = started.durationTo(Io.Clock.awake.now(runner_threaded_io));
    const cpu_elapsed = cpu_started.durationTo(Io.Clock.cpu_process.now(runner_threaded_io));
    // Dumping the trace is reporting work, so keep it out of the measured duration.
    if (status == .fail) if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
    testing.io_instance.deinit();
    const leak_count = testing.allocator_instance.detectLeaks();
    testing.allocator_instance.deinitWithoutLeakChecks();
    return .{
        .status = status,
        .failure = failure,
        .ns = std.math.lossyCast(u64, @max(0, elapsed.nanoseconds)),
        .cpu_ns = std.math.lossyCast(u64, @max(0, cpu_elapsed.nanoseconds)),
        .leak_count = leak_count,
    };
}

/// Wall time alone fails on a loaded host, where a test waits for a CPU it
/// never uses. Over budget means the wall time is over and either the process
/// spent that CPU itself or the wall time passed a ceiling no preemption
/// explains, which still catches tests that block on I/O or other threads.
fn overBudget(attempt: Attempt) bool {
    const budget_ns = @as(u128, slow_ms) * std.time.ns_per_ms;
    if (attempt.status != .pass or attempt.leak_count != 0 or log_err_count != 0) return false;
    if (attempt.ns <= budget_ns) return false;
    return attempt.cpu_ns > budget_ns or attempt.ns > budget_ns * wall_ceiling_factor;
}

fn runTest(init: std.process.Init.Minimal, index: usize) RunResult {
    @disableInstrumentation();
    const test_fn = builtin.test_functions[index];
    var attempt = runAttempt(init, test_fn);

    // Wall time includes host preemption. A fast-tier test fails the budget
    // only when an immediate rerun is also over it; the report keeps the rerun.
    if (fast_tier and overBudget(attempt)) {
        const first_ns = attempt.ns;
        attempt = runAttempt(init, test_fn);
        if (overBudget(attempt)) {
            attempt.status = .fail;
            attempt.failure = error.TestTooSlow;
            std.debug.print("test \"{s}\" exceeded the fast-tier limit twice: {d:.3} ms then {d:.3} ms ({d:.3} ms CPU) > {d} ms (REIRIN_TEST_SLOW_MS); start slow tests with try test_tier.requireSlow();\n", .{
                test_fn.name,
                @as(f64, @floatFromInt(first_ns)) / std.time.ns_per_ms,
                @as(f64, @floatFromInt(attempt.ns)) / std.time.ns_per_ms,
                @as(f64, @floatFromInt(attempt.cpu_ns)) / std.time.ns_per_ms,
                slow_ms,
            });
        }
    }
    var status = attempt.status;
    var failure = attempt.failure;
    const ns = attempt.ns;
    const leak_count = attempt.leak_count;
    if (leak_count != 0 or log_err_count != 0) {
        status = .fail;
        if (failure == null) failure = if (leak_count != 0) error.MemoryLeak else error.TestLoggedErrors;
    }
    const result: TestResult = .{
        .name = test_fn.name,
        .status = status,
        .ns = ns,
        .skip_reason = if (status == .skip) if (test_tier.last_skip) |skipped| skipped.reason else null else null,
    };
    if (report) |*output| output.record(result) catch |err| panic("unable to update test report: {t}", .{err});
    return .{ .test_result = result, .failure = failure, .leak_count = leak_count, .log_err_count = log_err_count };
}

fn printSkip(result: TestResult) void {
    if (test_tier.last_skip) |skipped| {
        std.debug.print("SKIP [{s}: {s}] ({d:.3} ms)\n", .{
            @tagName(skipped.reason), skipped.detail, @as(f64, @floatFromInt(result.ns)) / std.time.ns_per_ms,
        });
    } else {
        std.debug.print("SKIP [unspecified] ({d:.3} ms)\n", .{@as(f64, @floatFromInt(result.ns)) / std.time.ns_per_ms});
    }
}

pub const std_options: std.Options = .{
    .logFn = log,
};

var log_err_count: usize = 0;
var fba: std.heap.FixedBufferAllocator = .init(&fba_buffer);
var fba_buffer: [8192]u8 = undefined;
var stdin_buffer: [4096]u8 = undefined;
var stdout_buffer: [4096]u8 = undefined;
var stdin_reader: Io.File.Reader = undefined;
var stdout_writer: Io.File.Writer = undefined;
const runner_threaded_io: Io = Io.Threaded.global_single_threaded.io();

/// Backends without complete fuzz support still execute ordinary tests using
/// the selected terminal or server protocol.
const need_simple = switch (builtin.zig_backend) {
    .stage2_aarch64,
    .stage2_powerpc,
    .stage2_riscv64,
    => true,
    else => false,
};

const Shard = struct {
    index: usize = 0,
    count: usize = 1,

    fn parse(value: []const u8) !Shard {
        const separator = std.mem.findScalar(u8, value, '/') orelse return error.InvalidShard;
        const index = try std.fmt.parseUnsigned(usize, value[0..separator], 10);
        const count = try std.fmt.parseUnsigned(usize, value[separator + 1 ..], 10);
        if (index >= count) return error.InvalidShard;
        return .{ .index = index, .count = count };
    }

    fn testCount(shard: Shard) usize {
        const total = builtin.test_functions.len;
        if (shard.index >= total) return 0;
        return 1 + (total - 1 - shard.index) / shard.count;
    }

    // The wire index is dense within a shard; step through the filtered table at this stride.
    fn testIndex(shard: Shard, local_index: usize) usize {
        return shard.index + local_index * shard.count;
    }
};

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();

    if (builtin.cpu.arch.isSpirV()) {
        // SPIR-V needs an special test-runner
        return;
    }

    testing.environ = init.environ;
    fast_tier = test_tier.isFast();
    var threshold_buffer: [256]u8 = undefined;
    if (environmentValue(init.environ, "REIRIN_TEST_SLOW_MS", &threshold_buffer) catch |err| panic("unable to read REIRIN_TEST_SLOW_MS: {t}", .{err})) |value| {
        slow_ms = std.fmt.parseUnsigned(u64, value, 10) catch @panic("REIRIN_TEST_SLOW_MS must be an unsigned integer in milliseconds");
    }
    var report_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (environmentValue(init.environ, "REIRIN_TEST_REPORT", &report_buffer) catch |err| panic("unable to read REIRIN_TEST_REPORT: {t}", .{err})) |prefix| {
        report = Report.init(prefix) catch |err| panic("unable to create test report: {t}", .{err});
    }
    defer if (report) |output| output.file.close(runner_threaded_io);

    const args = init.args.toSlice(fba.allocator()) catch |err| panic("unable to parse command line args: {t}", .{err});

    var listen = false;
    var opt_cache_dir: ?[]const u8 = null;
    var shard: ?Shard = null;

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--listen=-")) {
            listen = true;
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            testing.random_seed = std.fmt.parseUnsigned(u32, arg["--seed=".len..], 0) catch
                @panic("unable to parse --seed command line argument");
        } else if (std.mem.startsWith(u8, arg, "--test-shard=")) {
            shard = Shard.parse(arg["--test-shard=".len..]) catch
                @panic("--test-shard must be <zero-based index>/<count>");
        } else if (std.mem.startsWith(u8, arg, "--cache-dir")) {
            opt_cache_dir = arg["--cache-dir=".len..];
        } else {
            panic("unrecognized command line argument: {s}", .{arg});
        }
    }

    if (builtin.fuzz) {
        const cache_dir = opt_cache_dir orelse @panic("missing --cache-dir=[path] argument");
        fuzz_abi.fuzzer_init(.fromSlice(cache_dir));
    }

    if (listen) {
        return mainServer(init, shard orelse .{}) catch |err| panic("internal test runner failure: {t}", .{err});
    } else {
        if (shard != null) @panic("--test-shard requires --listen=-");
        const failed = mainTerminal(init);
        if (failed) {
            if (report) |output| output.file.close(runner_threaded_io);
            std.process.exit(1);
        }
    }
}

fn mainServer(init: std.process.Init.Minimal, shard: Shard) !void {
    @disableInstrumentation();
    stdin_reader = .initStreaming(.stdin(), runner_threaded_io, &stdin_buffer);
    stdout_writer = .initStreaming(.stdout(), runner_threaded_io, &stdout_buffer);
    var server = try std.zig.Server.init(.{
        .in = &stdin_reader.interface,
        .out = &stdout_writer.interface,
        .zig_version = builtin.zig_version_string,
    });
    const test_count = shard.testCount();

    while (true) {
        const hdr = try server.receiveMessage();
        switch (hdr.tag) {
            .exit => {
                return;
            },
            .query_test_metadata => {
                testing.allocator_instance = .{};
                defer if (testing.allocator_instance.deinit() == .leak) {
                    @panic("internal test runner memory leak");
                };

                var string_bytes: std.ArrayList(u8) = .empty;
                defer string_bytes.deinit(testing.allocator);
                try string_bytes.append(testing.allocator, 0); // Reserve 0 for null.

                const names = try testing.allocator.alloc(u32, test_count);
                defer testing.allocator.free(names);
                const expected_panic_msgs = try testing.allocator.alloc(u32, test_count);
                defer testing.allocator.free(expected_panic_msgs);

                for (names, expected_panic_msgs, 0..) |*name, *expected_panic_msg, index| {
                    const test_fn = builtin.test_functions[shard.testIndex(index)];
                    name.* = @intCast(string_bytes.items.len);
                    try string_bytes.ensureUnusedCapacity(testing.allocator, test_fn.name.len + 1);
                    string_bytes.appendSliceAssumeCapacity(test_fn.name);
                    string_bytes.appendAssumeCapacity(0);
                    expected_panic_msg.* = 0;
                }

                try server.serveTestMetadata(.{
                    .names = names,
                    .expected_panic_msgs = expected_panic_msgs,
                    .string_bytes = string_bytes.items,
                });
            },

            .run_test => {
                const index = try server.receiveBody_u32();
                if (index >= test_count) return error.InvalidTestIndex;
                // Keep the protocol handshake immediately before executing the test.
                try server.serveStringMessage(.test_started, &.{});
                const result = runTest(init, shard.testIndex(index));
                // Skip reasons go to the report only: the build runner marks any
                // stderr as a warning and prints "failed command" for a passing run.
                // Stripped CI builds have no error return trace; name the error.
                if (result.test_result.status == .fail) if (result.failure) |err| {
                    std.debug.print("failed with error.{t}\n", .{err});
                };
                const TestResults = std.zig.Server.Message.TestResults;
                try server.serveTestResults(.{
                    .index = index,
                    .flags = .{
                        .status = result.test_result.status,
                        .fuzz = is_fuzz_test,
                        .log_err_count = std.math.lossyCast(
                            @FieldType(TestResults.Flags, "log_err_count"),
                            result.log_err_count,
                        ),
                        .leak_count = std.math.lossyCast(
                            @FieldType(TestResults.Flags, "leak_count"),
                            result.leak_count,
                        ),
                    },
                });
            },
            .start_fuzzing => {
                // This ensures that this code won't be analyzed and hence reference fuzzer symbols
                // since they are not present.
                if (!builtin.fuzz) unreachable;

                var gpa_instance: std.heap.DebugAllocator(.{}) = .init;
                defer if (gpa_instance.deinit() == .leak) {
                    @panic("internal test runner memory leak");
                };
                const gpa = gpa_instance.allocator();
                var io_instance: Io.Threaded = .init(gpa, .{
                    .argv0 = .init(init.args),
                    .environ = init.environ,
                });
                defer io_instance.deinit();
                const io = io_instance.io();

                const mode: fuzz_abi.LimitKind = @enumFromInt(try server.receiveBody_u8());
                const amount_or_instance = try server.receiveBody_u64();
                const main_instance = mode == .iterations or amount_or_instance == 0;

                if (main_instance) {
                    const coverage = fuzz_abi.fuzzer_coverage();
                    try server.serveCoverageIdMessage(
                        coverage.id,
                        coverage.runs,
                        coverage.unique,
                        coverage.seen,
                    );
                }

                const n_tests: u32 = try server.receiveBody_u32();
                const test_indexes = try gpa.alloc(u32, n_tests);
                defer gpa.free(test_indexes);
                fuzz_runner = .{
                    .indexes = test_indexes,
                    .server = &server,
                    .gpa = gpa,
                    .io = io,
                    .input_poller = undefined,
                };

                {
                    var large_name_buf: std.ArrayList(u8) = .empty;
                    defer large_name_buf.deinit(gpa);
                    for (test_indexes) |*i| {
                        const name_len = try server.receiveBody_u32();
                        const name = if (name_len <= server.in.buffer.len)
                            try server.in.take(name_len)
                        else large_name: {
                            try large_name_buf.resize(gpa, name_len);
                            try server.in.readSliceAll(large_name_buf.items);
                            break :large_name large_name_buf.items;
                        };

                        for (0.., builtin.test_functions) |test_i, test_fn| {
                            if (std.mem.eql(u8, name, test_fn.name)) {
                                i.* = @intCast(test_i);
                                break;
                            }
                        } else {
                            panic("fuzz test {s} no longer exists", .{name});
                        }

                        if (main_instance) {
                            const relocated_entry_addr = @intFromPtr(builtin.test_functions[i.*].func);
                            const entry_addr = fuzz_abi.fuzzer_unslide_address(relocated_entry_addr);
                            try server.serveU64Message(.fuzz_start_addr, entry_addr);
                        }
                    }
                }

                fuzz_abi.fuzzer_main(n_tests, testing.random_seed, mode, amount_or_instance);

                assert(mode != .forever);
                std.process.exit(0);
            },

            else => {
                std.debug.print("unsupported message: {x}\n", .{@intFromEnum(hdr.tag)});
                std.process.exit(1);
            },
        }
    }
}

fn mainTerminal(init: std.process.Init.Minimal) bool {
    @disableInstrumentation();
    if (builtin.fuzz) @panic("fuzz test requires server");

    const test_fn_list = builtin.test_functions;
    var ok_count: usize = 0;
    var skip_count: usize = 0;
    var fail_count: usize = 0;
    var fuzz_count: usize = 0;
    var logged_errors: usize = 0;
    var leaks: usize = 0;
    const root_node = std.Progress.start(runner_threaded_io, .{
        .root_name = "Test",
        .estimated_total_items = test_fn_list.len,
    });
    const have_tty = Io.File.stderr().isTty(runner_threaded_io) catch false;

    for (test_fn_list, 0..) |test_fn, i| {
        const test_node = root_node.start(test_fn.name, 0);
        if (!have_tty) std.debug.print("{d}/{d} {s}...", .{ i + 1, test_fn_list.len, test_fn.name });
        const result = runTest(init, i);
        switch (result.test_result.status) {
            .pass => {
                ok_count += 1;
                if (!have_tty) std.debug.print("OK ({d:.3} ms)\n", .{@as(f64, @floatFromInt(result.test_result.ns)) / std.time.ns_per_ms});
            },
            .skip => {
                skip_count += 1;
                if (have_tty) std.debug.print("{d}/{d} {s}...", .{ i + 1, test_fn_list.len, test_fn.name });
                printSkip(result.test_result);
            },
            .fail => {
                fail_count += 1;
                if (have_tty) std.debug.print("{d}/{d} {s}...", .{ i + 1, test_fn_list.len, test_fn.name });
                std.debug.print("FAIL ({t}, {d:.3} ms)\n", .{
                    result.failure.?, @as(f64, @floatFromInt(result.test_result.ns)) / std.time.ns_per_ms,
                });
            },
        }
        test_node.end();
        logged_errors += result.log_err_count;
        leaks += @intFromBool(result.leak_count != 0);
        fuzz_count += @intFromBool(is_fuzz_test);
    }
    root_node.end();
    if (ok_count == test_fn_list.len) {
        std.debug.print("All {d} tests passed.\n", .{ok_count});
    } else {
        std.debug.print("{d} passed; {d} skipped; {d} failed.\n", .{ ok_count, skip_count, fail_count });
    }
    if (logged_errors != 0) std.debug.print("{d} errors were logged.\n", .{logged_errors});
    if (leaks != 0) std.debug.print("{d} tests leaked memory.\n", .{leaks});
    if (fuzz_count != 0) std.debug.print("{d} fuzz tests found.\n", .{fuzz_count});
    return leaks != 0 or logged_errors != 0 or fail_count != 0;
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    @disableInstrumentation();
    if (@intFromEnum(message_level) <= @intFromEnum(std.log.Level.err)) {
        log_err_count +|= 1;
    }
    if (@intFromEnum(message_level) <= @intFromEnum(testing.log_level)) {
        std.debug.print(
            "[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n",
            args,
        );
    }
}

var is_fuzz_test: bool = undefined;
var fuzz_runner: if (builtin.fuzz) struct {
    indexes: []u32,
    server: *std.zig.Server,
    gpa: std.mem.Allocator,
    io: Io,
    input_poller: Io.Future(Io.Cancelable!void),

    comptime {
        assert(builtin.fuzz); // `fuzz_runner` was analyzed in non-fuzzing compilation
    }

    export fn runner_test_run(i: u32) void {
        @disableInstrumentation();

        fuzz_runner.server.serveU32Message(.fuzz_test_change, i) catch |e| switch (e) {
            error.WriteFailed => panic("failed to write to stdout: {t}", .{stdout_writer.err.?}),
        };

        testing.allocator_instance = .{};
        defer if (testing.allocator_instance.deinit() == .leak) std.process.exit(1);
        is_fuzz_test = false;

        builtin.test_functions[fuzz_runner.indexes[i]].func() catch |err| switch (err) {
            error.SkipZigTest => return,
            else => {
                if (@errorReturnTrace()) |trace| {
                    std.debug.dumpErrorReturnTrace(trace);
                }
                std.debug.print("failed with error.{t}\n", .{err});
                std.process.exit(1);
            },
        };

        if (!is_fuzz_test) @panic("missed call to std.testing.fuzz");
        if (log_err_count != 0) @panic("error logs detected");
    }

    export fn runner_test_name(i: u32) fuzz_abi.Slice {
        @disableInstrumentation();
        return .fromSlice(builtin.test_functions[fuzz_runner.indexes[i]].name);
    }

    export fn runner_broadcast_input(test_i: u32, bytes_slice: fuzz_abi.Slice) void {
        @disableInstrumentation();
        const bytes = bytes_slice.toSlice();
        fuzz_runner.server.serveBroadcastFuzzInputMessage(test_i, bytes) catch |e| switch (e) {
            error.WriteFailed => panic("failed to write to stdout: {t}", .{stdout_writer.err.?}),
        };
    }

    export fn runner_start_input_poller() void {
        @disableInstrumentation();
        const future = fuzz_runner.io.concurrent(inputPoller, .{}) catch |e| switch (e) {
            error.ConcurrencyUnavailable => @panic("failed to spawn concurrent fuzz input poller"),
        };
        fuzz_runner.input_poller = future;
    }

    export fn runner_stop_input_poller() void {
        @disableInstrumentation();
        assert(fuzz_runner.input_poller.cancel(fuzz_runner.io) == error.Canceled);
    }

    export fn runner_futex_wait(ptr: *const u32, expected: u32) bool {
        @disableInstrumentation();
        return fuzz_runner.io.futexWait(u32, ptr, expected) == error.Canceled;
    }

    export fn runner_futex_wake(ptr: *const u32, waiters: u32) void {
        @disableInstrumentation();
        fuzz_runner.io.futexWake(u32, ptr, waiters);
    }

    fn inputPoller() Io.Cancelable!void {
        @disableInstrumentation();
        switch (inputPollerInner()) {
            error.Canceled => return error.Canceled,
            error.ReadFailed => {
                if (stdin_reader.err.? == error.Canceled) return error.Canceled;
                panic("failed to read from stdin: {t}", .{stdin_reader.err.?});
            },
            error.EndOfStream => @panic("unexpected end of stdin"),
        }
    }

    fn inputPollerInner() (Io.Cancelable || Io.Reader.Error) {
        @disableInstrumentation();
        const server = fuzz_runner.server;
        var large_bytes_list: std.ArrayList(u8) = .empty;
        defer large_bytes_list.deinit(fuzz_runner.gpa);
        while (true) {
            const hdr = try server.receiveMessage();
            if (hdr.tag != .new_fuzz_input) {
                panic("unexpected message: {x}\n", .{@intFromEnum(hdr.tag)});
            }
            const test_i = try server.receiveBody_u32();
            const input_len = hdr.bytes_len - 4;
            const bytes = if (input_len <= server.in.buffer.len)
                try server.in.take(input_len)
            else bytes: {
                large_bytes_list.resize(fuzz_runner.gpa, @intCast(input_len)) catch @panic("OOM");
                try server.in.readSliceAll(large_bytes_list.items);
                break :bytes large_bytes_list.items;
            };
            if (fuzz_abi.fuzzer_receive_input(test_i, .fromSlice(bytes))) {
                return error.Canceled;
            }
        }
    }
} else void = undefined;

pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *std.testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    // Prevent this function from confusing the fuzzer by omitting its own code
    // coverage from being considered.
    @disableInstrumentation();

    // Some compiler backends are not capable of handling fuzz testing yet but
    // we still want CI test coverage enabled.
    if (need_simple) return;

    // Smoke test to ensure the test did not use conditional compilation to
    // contradict itself by making it not actually be a fuzz test when the test
    // is built in fuzz mode.
    is_fuzz_test = true;

    // Ensure no test failure occurred before starting fuzzing.
    if (log_err_count != 0) @panic("error logs detected");

    // libfuzzer is in a separate compilation unit so that its own code can be
    // excluded from code coverage instrumentation. It needs a function pointer
    // it can call for checking exactly one input. Inside this function we do
    // our standard unit test checks such as memory leaks, and interaction with
    // error logs.
    const global = struct {
        var ctx: @TypeOf(context) = undefined;

        fn test_one() callconv(.c) bool {
            @disableInstrumentation();
            testing.allocator_instance = .{};
            defer if (testing.allocator_instance.deinit() == .leak) std.process.exit(1);
            log_err_count = 0;
            testOne(ctx, @constCast(&testing.Smith{ .in = null })) catch |err| switch (err) {
                error.SkipZigTest => return true,
                else => {
                    const stderr = std.debug.lockStderr(&.{}).terminal();
                    p: {
                        if (@errorReturnTrace()) |trace| {
                            std.debug.writeStackTrace(trace, stderr) catch break :p;
                        }
                        stderr.writer.print("failed with error.{t}\n", .{err}) catch break :p;
                    }
                    std.process.exit(1);
                },
            };
            if (log_err_count != 0) {
                const stderr = std.debug.lockStderr(&.{}).terminal();
                stderr.writer.print("error logs detected\n", .{}) catch {};
                std.process.exit(1);
            }
            return false;
        }
    };

    if (builtin.fuzz) {
        // Preserve the calling test's allocator state
        const prev_allocator_state = testing.allocator_instance;
        testing.allocator_instance = .{};
        defer testing.allocator_instance = prev_allocator_state;

        global.ctx = context;
        fuzz_abi.fuzzer_set_test(&global.test_one);
        for (options.corpus) |elem|
            fuzz_abi.fuzzer_new_input(.fromSlice(elem));
        fuzz_abi.fuzzer_start_test();
        return;
    }

    // When the unit test executable is not built in fuzz mode, only run the
    // provided corpus.
    for (options.corpus) |input| {
        var smith: testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }

    // In case there is no provided corpus, also use an empty
    // string as a smoke test.
    var smith: testing.Smith = .{ .in = "" };
    try testOne(context, &smith);
}
