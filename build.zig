const std = @import("std");

const WasmSurface = enum {
    none,
    core,
    term,
};

const PgsoArtifact = enum {
    reirin,
    file_index,
    ui_activity,
    approval_review,
};

const NapiSurface = enum {
    none,
    core,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const pgso_artifact = b.option(
        PgsoArtifact,
        "pgso-artifact",
        "Emit ReleaseSafe LLVM bitcode for one PGO/PGSO artifact",
    );
    const pgso_llvm_link = b.option(
        []const u8,
        "pgso-llvm-link",
        "Path to the pinned LLVM llvm-link for combined reirin PGSO bitcode",
    );
    const wasm_surface = b.option(
        WasmSurface,
        "wasm-surface",
        "Build a WASI WebAssembly surface for JavaScript hosts (core or term)",
    ) orelse .none;
    const napi_surface = b.option(
        NapiSurface,
        "napi-surface",
        "Build a Node-API addon surface (core)",
    ) orelse .none;

    const version = readGitCommit(b);

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    build_options.addOption(WasmSurface, "wasm_surface", .none);

    const exe = b.addExecutable(.{
        .name = "reirin",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .stack_check = false,
            .stack_protector = false,
            .omit_frame_pointer = true,
            .unwind_tables = .none,
            .error_tracing = false,
            .strip = optimize != .Debug,
        }),
    });
    exe.root_module.addImport("build_options", build_options.createModule());
    addKernelTypes(b, exe.root_module, target);
    addJavascriptEngine(b, exe.root_module, target);
    addLuaEngine(b, exe.root_module, target);
    addPythonEngine(b, exe.root_module, target);

    b.installArtifact(exe);

    const computer_protocol = b.createModule(.{
        .root_source_file = b.path("src/core/computer/protocol.zig"),
        .target = target,
        .optimize = optimize,
    });
    const computer_x11 = b.createModule(.{
        .root_source_file = b.path("src/computer_helper/platform/x11_wire.zig"),
        .target = target,
        .optimize = optimize,
    });
    computer_x11.addImport("computer_protocol", computer_protocol);
    addComputerRemoteModules(b, exe.root_module, target);
    const computer_helper = b.addExecutable(.{
        .name = "reirin-computer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/computer_helper/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .Debug,
        }),
    });
    computer_helper.root_module.addImport("computer_protocol", computer_protocol);
    computer_helper.root_module.addImport("computer_x11", computer_x11);
    computer_helper.root_module.addImport("build_options", build_options.createModule());
    addComputerRemoteModules(b, computer_helper.root_module, target);
    configureComputerHelper(b, computer_helper.root_module, target);
    if (target.result.os.tag == .macos and @import("builtin").os.tag != .macos)
        computer_helper.linker_allow_shlib_undefined = true;
    const install_computer_helper = b.addInstallArtifact(computer_helper, .{});
    b.getInstallStep().dependOn(&install_computer_helper.step);
    b.step("computer-helper", "Build and install the computer helper").dependOn(&install_computer_helper.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run reirin");
    run_step.dependOn(&run_cmd.step);

    addTestSuites(b, target, optimize, build_options);

    if (wasm_surface != .none) {
        addWasmArtifact(b, wasm_surface, version);
    }
    if (napi_surface != .none) {
        addNapiArtifact(b, napi_surface, target, version);
    }

    const mcp_test_exports = b.createModule(.{
        .root_source_file = b.path("src/mcp_test_exports.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mcp_test_exports.addImport("build_options", build_options.createModule());
    addKernelTypes(b, mcp_test_exports, target);
    addComputerRemoteModules(b, mcp_test_exports, target);
    const mcp_dispatcher_e2e = b.addExecutable(.{
        .name = "mcp-stdio-dispatcher-driver",
        .root_module = b.createModule(.{
            .root_source_file = b.path(
                "tests/e2e/fixtures/mcp-stdio-dispatcher-driver.zig",
            ),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    mcp_dispatcher_e2e.root_module.addImport(
        "mcp_test_exports",
        mcp_test_exports,
    );
    const run_mcp_dispatcher_e2e = b.addRunArtifact(mcp_dispatcher_e2e);
    if (b.args) |args| run_mcp_dispatcher_e2e.addArgs(args);
    const mcp_dispatcher_e2e_step = b.step(
        "run-mcp-stdio-dispatcher-e2e",
        "Run the MCP stdio dispatcher E2E driver",
    );
    mcp_dispatcher_e2e_step.dependOn(&run_mcp_dispatcher_e2e.step);

    const terminal_client_fixture = b.addExecutable(.{
        .name = "terminal-client-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/terminal_client_fixture.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    terminal_client_fixture.root_module.addImport("build_options", build_options.createModule());
    const install_terminal_client_fixture = b.addInstallArtifact(terminal_client_fixture, .{});
    const terminal_client_fixture_step = b.step("terminal-client-fixture", "Build and install the terminal client E2E fixture");
    terminal_client_fixture_step.dependOn(&install_terminal_client_fixture.step);

    const computer_fixture = b.addExecutable(.{
        .name = "reirin-computer-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/e2e/fixtures/computer-fixture.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    computer_fixture.root_module.addImport("computer_x11", computer_x11);
    computer_fixture.root_module.addImport("computer_protocol", computer_protocol);
    const install_computer_fixture = b.addInstallArtifact(computer_fixture, .{});
    const computer_fixture_step = b.step("computer-fixture", "Build and install the native computer-use fixtures");
    computer_fixture_step.dependOn(&install_computer_fixture.step);
    if (target.result.os.tag == .linux and target.query.isNative()) {
        const gtk_fixture = b.addExecutable(.{
            .name = "reirin-computer-gtk-fixture",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/e2e/fixtures/computer-gtk-fixture.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const install_gtk_fixture = b.addInstallArtifact(gtk_fixture, .{});
        computer_fixture_step.dependOn(&install_gtk_fixture.step);
    }

    // --- file_index search benchmark ---
    const benchmark_exports_mod = b.createModule(.{
        .root_source_file = b.path("src/benchmark_exports.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addKernelTypes(b, benchmark_exports_mod, target);
    addComputerRemoteModules(b, benchmark_exports_mod, target);
    const file_index_bench = b.addExecutable(.{
        .name = "file-index-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/file_index_bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    file_index_bench.root_module.addImport("file_index", benchmark_exports_mod);
    const install_bench = b.addInstallArtifact(file_index_bench, .{});
    const bench_step = b.step("bench-file-index", "Build file_index search benchmark");
    bench_step.dependOn(&install_bench.step);

    const run_bench = b.addRunArtifact(file_index_bench);
    run_bench.step.dependOn(&install_bench.step);
    if (b.args) |args| run_bench.addArgs(args);
    const run_bench_step = b.step("run-bench-file-index", "Build and run file_index search benchmark");
    run_bench_step.dependOn(&run_bench.step);

    // --- UI activity progress benchmark ---
    const ui_activity_bench = b.addExecutable(.{
        .name = "ui-activity-progress-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/activity_progress.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    ui_activity_bench.root_module.addImport(
        "benchmark_exports",
        benchmark_exports_mod,
    );
    const install_ui_activity_bench = b.addInstallArtifact(ui_activity_bench, .{});
    const ui_activity_bench_step = b.step(
        "bench-ui-activity",
        "Build the UI activity progress benchmark",
    );
    ui_activity_bench_step.dependOn(&install_ui_activity_bench.step);

    const run_ui_activity_bench = b.addRunArtifact(ui_activity_bench);
    run_ui_activity_bench.step.dependOn(&install_ui_activity_bench.step);
    const run_ui_activity_bench_step = b.step(
        "run-bench-ui-activity",
        "Build and run the UI activity progress benchmark",
    );
    run_ui_activity_bench_step.dependOn(&run_ui_activity_bench.step);

    // --- file-diff approval review benchmark ---
    const approval_review_bench = b.addExecutable(.{
        .name = "approval-review-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/approval_review.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    approval_review_bench.root_module.addImport(
        "benchmark_exports",
        benchmark_exports_mod,
    );
    const install_approval_review_bench = b.addInstallArtifact(
        approval_review_bench,
        .{},
    );
    const approval_review_bench_step = b.step(
        "bench-approval-review",
        "Build the file-diff approval review benchmark",
    );
    approval_review_bench_step.dependOn(&install_approval_review_bench.step);

    const run_approval_review_bench = b.addRunArtifact(approval_review_bench);
    run_approval_review_bench.step.dependOn(&install_approval_review_bench.step);
    if (b.args) |args| run_approval_review_bench.addArgs(args);
    const run_approval_review_bench_step = b.step(
        "run-bench-approval-review",
        "Build and run the file-diff approval review benchmark",
    );
    run_approval_review_bench_step.dependOn(&run_approval_review_bench.step);

    const pgso_ir_step = b.step(
        "pgso-ir",
        "Emit selected ReleaseSafe LLVM bitcode for PGO/PGSO qualification",
    );
    if (pgso_artifact) |artifact| {
        const selected: *std.Build.Step.Compile = switch (artifact) {
            .reirin => exe,
            .file_index => file_index_bench,
            .ui_activity => ui_activity_bench,
            .approval_review => approval_review_bench,
        };
        const output_name = switch (artifact) {
            .reirin => "pgso/reirin.bc",
            .file_index => "pgso/file-index.bc",
            .ui_activity => "pgso/ui-activity.bc",
            .approval_review => "pgso/approval-review.bc",
        };
        if (artifact == .reirin) {
            if (pgso_llvm_link) |llvm_link| {
                if (optimize != .ReleaseSafe) {
                    pgso_ir_step.dependOn(&b.addFail("reirin pgso-ir requires -Doptimize=ReleaseSafe").step);
                } else if (!supportsJavascriptEngine(target)) {
                    pgso_ir_step.dependOn(&b.addFail("reirin pgso-ir requires a supported native JavaScript target").step);
                } else {
                    const combined = addEnginePgsoIr(b, selected, target, llvm_link);
                    const install_ir = b.addInstallFile(combined, output_name);
                    pgso_ir_step.dependOn(&install_ir.step);
                }
            } else {
                pgso_ir_step.dependOn(&b.addFail("reirin pgso-ir requires -Dpgso-llvm-link=<pinned llvm-link path>").step);
            }
        } else {
            const install_ir = b.addInstallFile(selected.getEmittedLlvmBc(), output_name);
            pgso_ir_step.dependOn(&install_ir.step);
        }
    } else {
        const missing_artifact = b.addFail(
            "pgso-ir requires -Dpgso-artifact",
        );
        pgso_ir_step.dependOn(&missing_artifact.step);
    }

    // Protocol fixtures are generated by a small executable. Query fixtures
    // exercise real path completion, which resolves paths through libc.
    const protocol_fixtures = b.addExecutable(.{
        .name = "protocol-fixtures",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/protocol_fixtures.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_protocol_fixtures = b.addRunArtifact(protocol_fixtures);
    run_protocol_fixtures.setCwd(b.path("."));
    run_protocol_fixtures.has_side_effects = true;
    b.step("protocol-fixtures", "Generate deterministic desktop JSON-RPC fixtures")
        .dependOn(&run_protocol_fixtures.step);
}

fn configureComputerHelper(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag == .windows) {
        inline for (.{ "user32", "gdi32", "kernel32", "advapi32", "ole32", "oleaut32", "windowscodecs", "dwmapi", "shcore" }) |lib|
            module.linkSystemLibrary(lib, .{});
    }
    if (target.result.os.tag == .macos) {
        module.link_libc = true;
        if (@import("builtin").os.tag == .macos) {
            // Explicit cross targets do not inherit the native SDK search paths.
            if (!target.query.isNative()) {
                const sdk = std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result) orelse
                    @panic("macOS builds require the Xcode command line tools SDK");
                module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
                module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
                module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/include" }) });
            }
            inline for (.{ "Cocoa", "CoreGraphics", "CoreFoundation", "ApplicationServices", "ScreenCaptureKit", "ImageIO" }) |framework|
                module.linkFramework(framework, .{});
            module.linkSystemLibrary("objc", .{});
        }
    }
}

const TestRoot = enum {
    reirin,
    telemetry,
    http_proxy,
    computer_protocol,
    test_tier,
    computer_helper,
    computer_x11,
    ui_activity_benchmark,
    approval_review_benchmark,
    javascript,
    lua,
    python,

    fn source(root: TestRoot) []const u8 {
        return switch (root) {
            .reirin => "src/main.zig",
            .telemetry => "src/telemetry_tests.zig",
            .http_proxy => "src/core/shared/http_proxy.zig",
            .computer_protocol => "src/core/computer/protocol.zig",
            .test_tier => "src/test_tier.zig",
            .computer_helper => "src/computer_helper/main.zig",
            .computer_x11 => "src/computer_helper/platform/x11_wire.zig",
            .ui_activity_benchmark => "benchmarks/activity_progress.zig",
            .approval_review_benchmark => "benchmarks/approval_review.zig",
            .javascript => "src/core/execution/javascript/runner.zig",
            .lua => "src/core/execution/lua/runner.zig",
            .python => "src/core/execution/python/runner.zig",
        };
    }

    fn focusedStep(root: TestRoot, b: *std.Build) []const u8 {
        return switch (root) {
            .computer_helper, .computer_x11 => "test-computer-helper",
            .http_proxy => "test-http-proxy",
            .ui_activity_benchmark => "test-ui-activity-benchmark",
            .approval_review_benchmark => "test-approval-review-benchmark",
            else => b.fmt("test-{s}", .{@tagName(root)}),
        };
    }
};

fn createTestModule(b: *std.Build, root: TestRoot, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, build_options: *std.Build.Step.Options) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(root.source()),
        .target = target,
        .optimize = optimize,
        .link_libc = switch (root) {
            .reirin, .telemetry, .javascript, .lua, .python => true,
            else => null,
        },
    });
    addKernelTypes(b, module, target);
    switch (root) {
        .reirin => {
            module.addImport("build_options", build_options.createModule());
            addComputerRemoteModules(b, module, target);
            addJavascriptEngine(b, module, target);
            addLuaEngine(b, module, target);
            addPythonEngine(b, module, target);
        },
        .telemetry => {
            module.addImport("build_options", build_options.createModule());
            addComputerRemoteModules(b, module, target);
        },
        .computer_helper, .computer_x11 => {
            const protocol = b.createModule(.{ .root_source_file = b.path("src/core/computer/protocol.zig"), .target = target, .optimize = optimize });
            module.addImport("computer_protocol", protocol);
            if (root == .computer_helper) {
                const x11 = b.createModule(.{ .root_source_file = b.path(TestRoot.computer_x11.source()), .target = target, .optimize = optimize });
                x11.addImport("computer_protocol", protocol);
                module.addImport("computer_x11", x11);
                module.addImport("build_options", build_options.createModule());
                addComputerRemoteModules(b, module, target);
                configureComputerHelper(b, module, target);
            }
        },
        .ui_activity_benchmark, .approval_review_benchmark => {
            const exports = b.createModule(.{ .root_source_file = b.path("src/benchmark_exports.zig"), .target = target, .optimize = optimize, .link_libc = true });
            addComputerRemoteModules(b, exports, target);
            module.addImport("benchmark_exports", exports);
        },
        .javascript => addJavascriptEngine(b, module, target),
        .lua => addLuaEngine(b, module, target),
        .python => addPythonEngine(b, module, target),
        .http_proxy, .computer_protocol, .test_tier => {},
    }
    return module;
}

fn addTierImport(module: *std.Build.Module, tier: *std.Build.Module) void {
    // Tests in imported modules use the same skip slot as the test runner.
    for (module.import_table.values()) |dependency| {
        if (dependency != tier) addTierImport(dependency, tier);
    }
    module.addImport("test_tier", tier);
}

fn addTestSuites(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, build_options: *std.Build.Step.Options) void {
    const filters = b.option([]const []const u8, "test-filter", "Run unit tests containing this text (repeatable)") orelse &.{};
    const shard_count = b.option(usize, "test-shards", "Number of test processes per root (default: 1)") orelse 1;
    if (shard_count == 0) std.process.fatal("-Dtest-shards must be at least 1", .{});
    const full = b.step("test", "Run all unit tests with installed product fixtures");
    const fast = b.step("test-fast", "Run Debug fast-tier unit tests without installation");
    for (std.meta.tags(TestRoot)) |root| {
        if (root != .computer_x11 or target.result.os.tag == .linux) {
            const focused_name = root.focusedStep(b);
            const focused = if (b.top_level_steps.get(focused_name)) |existing| &existing.step else b.step(focused_name, b.fmt("Run focused {s} tests", .{@tagName(root)}));
            for ([_]bool{ false, true }) |is_fast| {
                if (!is_fast or (root != .javascript and root != .lua and root != .python)) {
                    const mode = if (is_fast) .Debug else optimize;
                    const module = createTestModule(b, root, target, mode, build_options);
                    const tier = if (root == .test_tier) module else b.createModule(.{ .root_source_file = b.path("src/test_tier.zig"), .target = target, .optimize = mode });
                    addTierImport(module, tier);
                    const tests = b.addTest(.{
                        .name = b.fmt("{s}-{s}", .{ @tagName(root), if (is_fast) "fast" else "full" }),
                        .root_module = module,
                        .filters = if (root == .telemetry and filters.len == 0) &.{"telemetry"} else filters,
                        .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .server },
                    });
                    if (root == .computer_helper and target.result.os.tag == .macos and @import("builtin").os.tag != .macos)
                        tests.linker_allow_shlib_undefined = true;
                    for (0..shard_count) |shard| {
                        const run = b.addRunArtifact(tests);
                        if (shard_count > 1) {
                            run.setName(b.fmt("{s} (shard {d}/{d})", .{ run.step.name, shard + 1, shard_count }));
                            run.addArg(b.fmt("--test-shard={d}/{d}", .{ shard, shard_count }));
                        }
                        run.setEnvironmentVariable("REIRIN_TEST_TIER", if (is_fast) "fast" else "full");
                        // Reports and timing budgets are runtime inputs, never cached results.
                        run.has_side_effects = true;
                        if (is_fast) {
                            run.removeEnvironmentVariable("REIRIN_TEST_PRODUCT_EXE");
                            fast.dependOn(&run.step);
                        } else {
                            run.step.dependOn(b.getInstallStep());
                            run.setEnvironmentVariable("REIRIN_TEST_PRODUCT_EXE", b.getInstallPath(.bin, "reirin"));
                            full.dependOn(&run.step);
                            focused.dependOn(&run.step);
                        }
                    }
                }
            }
        }
    }
}

fn addKernelTypes(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    module.addImport("kernel_types", b.createModule(.{
        .root_source_file = b.path("src/core/execution/kernel_types.zig"),
        .target = target,
        .optimize = module.optimize,
    }));
}

fn addComputerRemoteModules(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const http_proxy = b.createModule(.{
        .root_source_file = b.path("src/core/shared/http_proxy.zig"),
        .target = target,
        .optimize = module.optimize,
    });
    module.addImport("http_proxy", http_proxy);
}

// Must match javascript/runner.zig. Unsupported hosts import only the stub;
// in particular the WebAssembly surfaces never compile/link QuickJS.
fn supportsJavascriptEngine(target: std.Build.ResolvedTarget) bool {
    const os = target.result.os.tag;
    const arch = target.result.cpu.arch;
    return (os == .linux or os == .macos) and (arch == .x86_64 or arch == .aarch64);
}

// One source/define list for ordinary binaries and whole-program PGSO input.
fn javascriptSources(b: *std.Build) [6]std.Build.LazyPath {
    const quickjs = b.dependency("quickjs", .{});
    return .{
        quickjs.path("quickjs.c"),
        quickjs.path("dtoa.c"),
        quickjs.path("libregexp.c"),
        quickjs.path("libunicode.c"),
        b.path("src/core/execution/javascript/bridge.c"),
        b.path("src/core/execution/javascript/visual_bridge.c"),
    };
}

fn javascriptCFlags(target: std.Build.ResolvedTarget, optimize: ?std.builtin.OptimizeMode) []const []const u8 {
    // On macOS arm64, unoptimized JS_CallInternal frames (~80 KiB) can exhaust the 512 KiB JS stack budget in ordinary tool calls.
    // On musl ReleaseSafe, QuickJS's arena usable-size helper triggers a Clang UBSan trap during JS_NewRuntime.
    if (optimize == .Debug) {
        return &.{ "-O2", "-std=c11", "-D_GNU_SOURCE", "-D__STDC_NO_ATOMICS__=1" };
    }
    if (target.result.abi.isMusl()) {
        return &.{ "-O2", "-std=c11", "-D_GNU_SOURCE", "-DNDEBUG", "-D__STDC_NO_ATOMICS__=1", "-fno-sanitize=undefined" };
    }
    return &.{ "-O2", "-std=c11", "-D_GNU_SOURCE", "-DNDEBUG", "-D__STDC_NO_ATOMICS__=1" };
}

fn addJavascriptEngine(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (!supportsJavascriptEngine(target)) return;
    module.addIncludePath(b.dependency("quickjs", .{}).path(""));
    for (javascriptSources(b)) |source| {
        module.addCSourceFile(.{ .file = source, .flags = javascriptCFlags(target, module.optimize) });
    }
    module.linkSystemLibrary("m", .{});
}

fn addEnginePgsoIr(
    b: *std.Build,
    selected: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    llvm_link: []const u8,
) std.Build.LazyPath {
    // Resolve cross-translation-unit C references BEFORE internalization:
    // llvm-link --internalize applies to each imported module in order.
    const engine_merge = b.addSystemCommand(&.{llvm_link});
    addEnginePgsoObjects(b, engine_merge, target, "javascript", &javascriptSources(b), &.{b.dependency("quickjs", .{}).path("")}, javascriptCFlags(target, .ReleaseSafe));
    addEnginePgsoObjects(b, engine_merge, target, "lua", &luaSources(b), &.{b.dependency("lua", .{}).path("src")}, luaCFlags(.ReleaseSafe));
    addEnginePgsoObjects(b, engine_merge, target, "python", pythonSources(b), &pythonIncludePaths(b), pythonCFlags(.ReleaseSafe));
    engine_merge.addArg("-o");
    const engine_ir = engine_merge.addOutputFileArg("javascript.bc");
    // Preserve the first (Zig) input's public definitions and make the complete
    // C engine internal, matching the profile-use/outlining public-surface gate.
    const merge = b.addSystemCommand(&.{ llvm_link, "--internalize" });
    merge.addFileArg(selected.getEmittedLlvmBc());
    merge.addFileArg(engine_ir);
    merge.addArg("-o");
    return merge.addOutputFileArg("reirin.bc");
}

fn addEnginePgsoObjects(
    b: *std.Build,
    merge: *std.Build.Step.Run,
    target: std.Build.ResolvedTarget,
    name: []const u8,
    sources: []const std.Build.LazyPath,
    includes: []const std.Build.LazyPath,
    flags: []const []const u8,
) void {
    for (sources, 0..) |source, index| {
        const object = b.addObject(.{
            .name = b.fmt("{s}-pgso-{d}", .{ name, index }),
            .root_module = b.createModule(.{
                .target = target,
                .optimize = .ReleaseSafe,
                .link_libc = true,
                .stack_check = false,
                .stack_protector = false,
                .omit_frame_pointer = true,
                .unwind_tables = .none,
                .strip = true,
            }),
        });
        for (includes) |path| object.root_module.addIncludePath(path);
        object.root_module.addCSourceFile(.{ .file = source, .flags = flags });
        // C-only LTO objects contain the C bitcode; getEmittedLlvmBc() is Zig-only.
        object.lto = .full;
        merge.addFileArg(object.getEmittedBin());
    }
}

fn addWasmArtifact(
    b: *std.Build,
    surface: WasmSurface,
    version: []const u8,
) void {
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });
    const name = switch (surface) {
        .core => "reirin-core",
        .term => "reirin-term",
        .none => unreachable,
    };
    const description = switch (surface) {
        .core => "Build the headless reirin WebAssembly artifact",
        .term => "Build the terminal reirin WebAssembly artifact",
        .none => unreachable,
    };

    const wasm_options = b.addOptions();
    wasm_options.addOption([]const u8, "version", version);
    wasm_options.addOption(WasmSurface, "wasm_surface", surface);

    const wasm_root = switch (surface) {
        .core => "src/wasm_core_main.zig",
        .term => "src/wasm_term_main.zig",
        .none => unreachable,
    };
    const wasm_exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(wasm_root),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .link_libc = true,
            .stack_check = false,
            .stack_protector = false,
            .omit_frame_pointer = true,
            .unwind_tables = .none,
            .error_tracing = false,
            .strip = true,
        }),
    });
    if (surface == .core) wasm_exe.stack_size = 1024 * 1024;
    wasm_exe.root_module.addImport("build_options", wasm_options.createModule());
    addKernelTypes(b, wasm_exe.root_module, wasm_target);
    addComputerRemoteModules(b, wasm_exe.root_module, wasm_target);

    const install_wasm = b.addInstallArtifact(wasm_exe, .{});
    const wasm_step = b.step(name ++ "-wasm", description);
    wasm_step.dependOn(&install_wasm.step);
    b.getInstallStep().dependOn(&install_wasm.step);
}

fn addNapiArtifact(
    b: *std.Build,
    surface: NapiSurface,
    target: std.Build.ResolvedTarget,
    version: []const u8,
) void {
    const napi_options = b.addOptions();
    napi_options.addOption([]const u8, "version", version);
    napi_options.addOption(NapiSurface, "napi_surface", surface);

    const root = switch (surface) {
        .core => "src/napi_core_main.zig",
        .none => unreachable,
    };
    const lib = b.addLibrary(.{
        .name = "libreirin",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
            .strip = true,
        }),
    });
    lib.root_module.addImport("build_options", napi_options.createModule());
    addKernelTypes(b, lib.root_module, target);
    addComputerRemoteModules(b, lib.root_module, target);
    addJavascriptEngine(b, lib.root_module, target);
    addLuaEngine(b, lib.root_module, target);
    addPythonEngine(b, lib.root_module, target);
    const node_include = b.option(
        []const u8,
        "node-include-dir",
        "Directory containing node_api.h for the N-API addon",
    ) orelse discoverNodeIncludeDir(b);
    lib.root_module.addSystemIncludePath(.{ .cwd_relative = node_include });
    lib.linker_allow_shlib_undefined = true;

    const install = b.addInstallArtifact(lib, .{ .dest_sub_path = "libreirin.node" });
    const step = b.step("libreirin-napi", "Build the libreirin Node-API core addon");
    step.dependOn(&install.step);
    b.getInstallStep().dependOn(&install.step);
}

fn discoverNodeIncludeDir(b: *std.Build) []const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(
        &.{ "node", "-p", "require('node:path').join(require('node:path').dirname(process.execPath), '..', 'include', 'node')" },
        &code,
        .ignore,
    ) catch std.process.fatal("Node.js is required to locate node_api.h; pass -Dnode-include-dir=<path>", .{});
    if (code != 0) std.process.fatal("could not locate node_api.h; pass -Dnode-include-dir=<path>", .{});
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    return b.allocator.dupe(u8, trimmed) catch std.process.fatal("could not allocate Node include path", .{});
}

fn readGitCommit(b: *std.Build) []const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(
        &.{ "git", "rev-parse", "--short=12", "HEAD" },
        &code,
        .ignore,
    ) catch return "unknown";
    if (code != 0) return "unknown";
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    return b.allocator.dupe(u8, trimmed) catch "unknown";
}

// Compile only the VM, auxiliary library, and selected safe libraries.
fn luaSources(b: *std.Build) [27]std.Build.LazyPath {
    const lua = b.dependency("lua", .{});
    return .{
        lua.path("src/lapi.c"),
        lua.path("src/lcode.c"),
        lua.path("src/lctype.c"),
        lua.path("src/ldebug.c"),
        lua.path("src/ldo.c"),
        lua.path("src/ldump.c"),
        lua.path("src/lfunc.c"),
        lua.path("src/lgc.c"),
        lua.path("src/llex.c"),
        lua.path("src/lmem.c"),
        lua.path("src/lobject.c"),
        lua.path("src/lopcodes.c"),
        lua.path("src/lparser.c"),
        lua.path("src/lstate.c"),
        lua.path("src/lstring.c"),
        lua.path("src/ltable.c"),
        lua.path("src/ltm.c"),
        lua.path("src/lundump.c"),
        lua.path("src/lvm.c"),
        lua.path("src/lzio.c"),
        lua.path("src/lauxlib.c"),
        lua.path("src/lbaselib.c"),
        lua.path("src/lstrlib.c"),
        lua.path("src/ltablib.c"),
        lua.path("src/lmathlib.c"),
        lua.path("src/lutf8lib.c"),
        b.path("src/core/execution/lua/bridge.c"),
    };
}

fn luaCFlags(optimize: ?std.builtin.OptimizeMode) []const []const u8 {
    return if (optimize == .Debug)
        &.{ "-std=c11", "-D_POSIX_C_SOURCE=200809L", "-DMAXCCALLS=100", "-DLUAI_MAXCCALLS=200" }
    else
        &.{ "-std=c11", "-D_POSIX_C_SOURCE=200809L", "-DNDEBUG", "-DMAXCCALLS=100", "-DLUAI_MAXCCALLS=200" };
}

fn addLuaEngine(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (!supportsJavascriptEngine(target)) return;
    module.addIncludePath(b.dependency("lua", .{}).path("src"));
    for (luaSources(b)) |source| {
        module.addCSourceFile(.{ .file = source, .flags = luaCFlags(module.optimize) });
    }
    module.linkSystemLibrary("m", .{});
}

fn pythonSources(b: *std.Build) []const std.Build.LazyPath {
    const names = [_][]const u8{
        "mpstate",       "nlr",           "nlrsetjmp",      "malloc",      "gc",           "pystack",        "qstr",         "vstr",
        "mpprint",       "unicode",       "mpz",            "reader",      "lexer",        "parse",          "scope",        "compile",
        "emitcommon",    "emitbc",        "asmbase",        "formatfloat", "parsenumbase", "parsenum",       "emitglue",     "persistentcode",
        "runtime",       "runtime_utils", "scheduler",      "nativeglue",  "pairheap",     "ringbuf",        "cstack",       "stackctrl",
        "argcheck",      "warning",       "profile",        "map",         "obj",          "objarray",       "objattrtuple", "objbool",
        "objboundmeth",  "objcell",       "objclosure",     "objcode",     "objcomplex",   "objdeque",       "objdict",      "objenumerate",
        "objexcept",     "objfilter",     "objfloat",       "objfun",      "objgenerator", "objgetitemiter", "objint",       "objint_longlong",
        "objint_mpz",    "objlist",       "objmap",         "objmodule",   "objobject",    "objpolyiter",    "objproperty",  "objnone",
        "objnamedtuple", "objrange",      "objreversed",    "objringio",   "objset",       "objsingleton",   "objslice",     "objstr",
        "objstrunicode", "objstringio",   "objtuple",       "objtype",     "objzip",       "opmethods",      "sequence",     "stream",
        "binary",        "builtinevex",   "builtinhelp",    "modarray",    "modbuiltins",  "modcollections", "modgc",        "modio",
        "modmath",       "modcmath",      "modmicropython", "modstruct",   "modsys",       "moderrno",       "modthread",    "vm",
        "bc",            "showbc",        "repl",           "smallint",    "frozenmod",
    };
    const sources = b.allocator.alloc(std.Build.LazyPath, names.len + 2) catch @panic("OOM");
    const micropython = b.dependency("micropython", .{});
    for (names, 0..) |name, i| sources[i] = if (std.mem.eql(u8, name, "runtime") or std.mem.eql(u8, name, "vm") or std.mem.eql(u8, name, "parse") or std.mem.eql(u8, name, "vstr") or std.mem.eql(u8, name, "stream") or std.mem.eql(u8, name, "bc"))
        b.path(b.fmt("src/core/execution/python/generated/{s}.c", .{name}))
    else
        micropython.path(b.fmt("py/{s}.c", .{name}));
    sources[names.len] = micropython.path("shared/runtime/gchelper_generic.c");
    sources[names.len + 1] = b.path("src/core/execution/python/bridge.c");
    return sources;
}

fn pythonCFlags(optimize: ?std.builtin.OptimizeMode) []const []const u8 {
    // Like QuickJS: unoptimized interpreter loops make wall-clock compute budgets
    // race the heap and step limits on a loaded host, so the VM is always optimized.
    return if (optimize == .Debug)
        &.{ "-O2", "-std=c11", "-D_POSIX_C_SOURCE=200809L" }
    else
        &.{ "-O2", "-std=c11", "-D_POSIX_C_SOURCE=200809L", "-DNDEBUG" };
}

fn pythonIncludePaths(b: *std.Build) [3]std.Build.LazyPath {
    return .{
        b.path("src/core/execution/python"),
        b.dependency("micropython", .{}).path(""),
        b.path("src/core/execution/python/generated"),
    };
}

fn addPythonEngine(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (!supportsJavascriptEngine(target)) return;
    for (pythonIncludePaths(b)) |path| module.addIncludePath(path);
    for (pythonSources(b)) |source| {
        module.addCSourceFile(.{ .file = source, .flags = pythonCFlags(module.optimize) });
    }
    module.linkSystemLibrary("m", .{});
}
