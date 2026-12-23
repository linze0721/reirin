import { execFileSync, spawnSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";
import { describe, expect, test } from "bun:test";
import { productionZig, zigFunctionBodies } from "./render-lab/audit-direct-writes";

const repoRoot = join(import.meta.dir, "..", "..");
const auditScript = join(import.meta.dir, "render-lab", "audit-direct-writes.ts");

type Fixture = {
  name: string;
  path: string;
  source: string;
  accepted: boolean;
};

function writeSource(root: string, path: string, source: string): void {
  const fullPath = join(root, path);
  mkdirSync(join(fullPath, ".."), { recursive: true });
  writeFileSync(fullPath, `${source.trim()}\n`);
}

function writeFrameCommit(root: string, writes = 1): void {
  writeSource(
    root,
    "src/ui/transcript/io.zig",
    `fn writeFrameBytes(shell: anytype, bytes: []const u8) void {
${"    _ = shell.stdout_file.writeStreaming(io, &.{}, &.{bytes}, 1);\n".repeat(writes)}}`,
  );
}

function runFixture(fixture: Fixture): ReturnType<typeof spawnSync> {
  const root = mkdtempSync(join(tmpdir(), "reirin-direct-write-audit-"));
  try {
    writeFrameCommit(root);
    writeSource(root, fixture.path, fixture.source);
    return spawnSync("bun", [auditScript, "--repo-root", root], {
      cwd: repoRoot,
      encoding: "utf8",
    });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

function zigSources(root: string): Array<{ path: string; source: string }> {
  const files: Array<{ path: string; source: string }> = [];
  const visit = (dir: string): void => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) {
        visit(path);
      } else if (entry.isFile() && entry.name.endsWith(".zig")) {
        files.push({
          path: relative(repoRoot, path),
          source: readFileSync(path, "utf8"),
        });
      }
    }
  };
  visit(root);
  return files.sort((a, b) => a.path.localeCompare(b.path));
}

type Source = { path: string; source: string };

function assertRenderAuthority(sources: Source[]): void {
  const rendererPath = "src/ui/daemon_render.zig";
  const appPath = "src/core/app/daemon_app.zig";
  const surfacesPath = "src/ui/daemon_surfaces.zig";
  const inputPath = "src/ui/daemon_input.zig";
  const guarded = sources.filter(({ path }) => path === appPath || /^src\/ui\/daemon_[^/]+\.zig$/.test(path))
    .map(({ path, source }) => ({ path, source, code: productionZig(source), functions: zigFunctionBodies(source) }));
  const ownedReferences = (symbol: string): string[] => guarded.flatMap(({ path, code, functions }) => {
    return [...code.matchAll(new RegExp(`\\b${symbol}\\b`, "g"))].map((match) => {
      const owner = functions.filter((fn) => fn.start <= match.index! && fn.end >= match.index!)
        .sort((a, b) => b.start - a.start)[0];
      const declaration = owner && match.index! <= owner.end - owner.body.length - 1;
      return `${path}:${owner?.name ?? "<top-level>"}${declaration ? ":declaration" : ""}`;
    });
  }).sort();
  const pin = (symbol: string, expected: string[]): void => {
    const actual = ownedReferences(symbol);
    if (JSON.stringify(actual) !== JSON.stringify(expected.sort())) {
      throw new Error(`render authority ${symbol}: ${JSON.stringify(actual)}; expected ${JSON.stringify(expected)}`);
    }
  };
  const r = (fn: string) => `${rendererPath}:${fn}`;
  const a = (fn: string) => `${appPath}:${fn}`;
  const s = (fn: string) => `${surfacesPath}:${fn}`;
  // Count references, not just calls: taking a function value is also a bypass.
  pin("flush_frame", [r("flush_frame:declaration"), r("flush_frame_within_budget"), a("request_error")]);
  pin("flush_frame_within_budget", [r("flush_frame_within_budget:declaration"), a("commit_frame")]);
  pin("beginAttempt", [r("flush_frame")]);
  pin("render_frame_attempt", [r("render_frame_attempt:declaration"), r("flush_frame")]);
  pin("buildAndFlushFrame", [r("render_frame_attempt")]);
  pin("render_approval_screen", [r("render_approval_screen:declaration"), r("render_frame_attempt")]);
  pin("render_crew", [s("render_crew:declaration"), r("render_frame_attempt")]);
  pin("render_crew_screen", [s("render_crew_screen:declaration"), s("render_crew")]);
  pin("writeLifecycleTerminalBytes", [a("emit_bell"), a("shutdown"), r("render_approval_screen"), s("render_crew_screen")]);
  // FrameAckTestApp.partial_frame is the test-only fault-injection sink: it wraps
  // the real TranscriptRuntime sink and is installed only from test blocks.
  pin("frameSink", [r("frameSink:declaration"), r("frameSink"), r("partial_frame")]);
  pin("partial_frame", [r("partial_frame:declaration")]);
  pin("write_osc52", [`${inputPath}:write_osc52:declaration`, `${inputPath}:copy_osc52`]);
  pin("copy_osc52", [`${inputPath}:copy_osc52:declaration`, `${inputPath}:clipboard`]);
  pin("write_frame", [r("partial_frame"), r("partial_frame")]);
  for (const symbol of ["writeFrameBytes", "writeTerminalBytes", "flush_writer"]) pin(symbol, []);
  for (const file of guarded.filter(({ path }) => path !== appPath)) {
    if (/\bcommit_frame\b/.test(file.code)) throw new Error(`render authority commit_frame bypass in ${file.path}`);
  }

  const body = (path: string, name: string, raw = false): string => {
    const file = guarded.find((candidate) => candidate.path === path);
    if (!file) throw new Error(`missing authority source ${path}`);
    const matches = file.functions.filter((fn) => fn.name === name);
    if (matches.length !== 1) throw new Error(`expected one actual body for ${name}, found ${matches.length}`);
    const fn = matches[0]!;
    return raw ? file.source.slice(fn.end - fn.body.length, fn.end) : fn.body;
  };
  // Exact delegation prevents an early return, extra nested writer, or a
  // comment/string/test containing the expected call from satisfying the gate.
  if (!/^\s*if\s*\(deferred_stream_frame_due_ms\(app\)\s*!=\s*null\)\s*return false;\s*return flush_frame\(app\);\s*$/.test(body(rendererPath, "flush_frame_within_budget"))) {
    throw new Error("budget wrapper must only gate and delegate to flush_frame(app)");
  }
  const attempt = body(rendererPath, "render_frame_attempt");
  if (!/\.file_approval_screen\s*=>\s*return render_approval_screen\(app,\s*sample\)/.test(attempt) ||
      !/\.crew_view_screen\s*=>\s*return\s*\.\{\s*\.shadow_state\s*=\s*\.committed,\s*\.motion\s*=\s*Surfaces\.render_crew\(app,\s*sample\)\s*\}/.test(attempt)) {
    throw new Error("alternate painters must remain branches of the admitted frame attempt");
  }
  if (!/^\s*return render_crew_screen\(app,\s*sample\) catch \|err\|\s*\{[\s\S]*\};\s*$/.test(body(surfacesPath, "render_crew"))) {
    throw new Error("crew painter must delegate from its renderer-only entry");
  }
  if (!/writeLifecycleTerminalBytes\(&app\.shell,\s*&app\.metrics,\s*frame\.bytes\)/.test(body(surfacesPath, "render_crew_screen")) ||
      !/writeLifecycleTerminalBytes\(&app\.shell,\s*&app\.metrics,\s*screen\.bytes\)/.test(body(rendererPath, "render_approval_screen"))) {
    throw new Error("alternate delivery must use the prepared screen bytes");
  }
  if (!/^\s*const self:\s*\*App\s*=\s*@ptrCast\(@alignCast\(raw\)\);\s*app_lifecycle\.writeLifecycleTerminalBytes\(&self\.shell,\s*&self\.metrics,\s*"\\x07"\) catch \{\};\s*$/.test(body(appPath, "emit_bell", true))) {
    throw new Error("notification bell may emit only BEL, never a frame payload");
  }
  const compact = (value: string): string => value.replace(/\s+/g, "");
  const osc52 = String.raw`
    try writer.writeAll("\x1b]52;c;");
    var encoded: [4096]u8 = undefined;
    var offset: usize = 0;
    while (offset < bytes.len) {
      const end = offset + @min(bytes.len - offset, encoded.len / 4 * 3);
      try writer.writeAll(std.base64.standard.Encoder.encode(&encoded, bytes[offset..end]));
      offset = end;
    }
    try writer.writeAll("\x07");
  `;
  if (compact(body(inputPath, "write_osc52", true)) !== compact(osc52) ||
      compact(body(inputPath, "copy_osc52")) !== compact(`
        var buffer: [4096]u8 = undefined;
        var output = std.Io.File.stdout().writer(io_mod.getIo(), &buffer);
        write_osc52(&output.interface, bytes) catch return error.CopyFailed;
        output.interface.flush() catch return error.CopyFailed;
        return true;
      `)) {
    throw new Error("clipboard terminal owner may only emit bounded base64 OSC52 control");
  }
  if (!/try self\.shutdown_client\(\);\s*self\.release_terminal\(\);\s*shutdown_trace\.mark\(\s*\);\s*if \(self\.resume_handoff\) \|id\|\s*\{\s*var buffer: \[512\]u8 = undefined;\s*const receipt = try ui_render\.formatResumeHandoff\(&buffer, self\.locale, id, self\.shell\.layout\.cols\);\s*try app_lifecycle\.writeLifecycleTerminalBytes\(&self\.shell, &self\.metrics, receipt\);\s*\}/.test(body(appPath, "shutdown"))) {
    throw new Error("shutdown output must be a resume receipt after terminal release");
  }
  // session_busy text already ends in a newline; other failures get one appended.
  if (!/self\.release_terminal\(\);\s*const busy = std\.mem\.eql\(u8, code, "session_busy"\);\s*const text = if \(busy\) @import\("\.\.\/i18n\/messages\/app_runtime\.zig"\)\.text\(self\.locale, \.session_busy\) else message orelse localized\(self\.locale, \.request_failed\);\s*try std\.Io\.File\.stderr\(\)\.writeStreamingAll\(io_mod\.getIo\(\), text\);\s*if \(!busy\) try std\.Io\.File\.stderr\(\)\.writeStreamingAll\(io_mod\.getIo\(\), "\\n"\);\s*return error\.DaemonAttachFailed;/.test(body(appPath, "request_error", true))) {
    throw new Error("resume failure diagnostics must follow terminal release");
  }
}

describe("tui: direct-write audit", () => {
  test("classifies the real repository with one frame commit", () => {
    const output = execFileSync(
      "bun",
      [auditScript, "--repo-root", repoRoot, "--inventory"],
      { cwd: repoRoot, encoding: "utf8" },
    );
    expect(output).toContain("frame_commit=1");
    expect(output).toContain("unclassified=0");
    expect(output).toMatch(
      /path=src\/core\/app\/daemon_app\.zig .*function=init_with_backend .*primitive=stdio_acquisition category=interactive_terminal_owner/,
    );
  });

  test("accepts owned forms and rejects unowned acquisition or writes", () => {
    const fixtures: Fixture[] = [
      {
        name: "daemon client stores the interactive stdout handle",
        path: "src/core/app/daemon_app.zig",
        accepted: true,
        source: `const std = @import("std");
          fn init_with_backend() App {
            return .{ .shell = TranscriptRuntime.init(std.Io.File.stdout()) };
          }`,
      },
      {
        name: "daemon client init cannot write through its ownership exception",
        path: "src/core/app/daemon_app.zig",
        accepted: false,
        source: `const std = @import("std");
          fn init_with_backend() !void {
            try std.Io.File.stdout().writeStreamingAll(io, "unowned");
          }`,
      },
      {
        name: "daemon client ownership exception is function scoped",
        path: "src/core/app/daemon_app.zig",
        accepted: false,
        source: `const std = @import("std");
          fn unrelated() App {
            return .{ .shell = TranscriptRuntime.init(std.Io.File.stdout()) };
          }`,
      },
      {
        name: "retired main App no longer owns the interactive stdout handle",
        path: "src/main.zig",
        accepted: false,
        source: `const std = @import("std");
          fn init() App {
            return .{ .shell = TranscriptRuntime.init(std.Io.File.stdout()) };
          }`,
      },
      {
        name: "Windows console mode and geometry access",
        path: "src/ui/terminal/terminal.zig",
        accepted: true,
        source: `const std = @import("std");
          fn capture() void {
            _ = GetConsoleMode(std.Io.File.stdout().handle, &mode);
          }
          fn enable() void {
            _ = SetConsoleMode(std.Io.File.stdout().handle, mode);
          }
          fn restore() void {
            _ = SetConsoleMode(std.Io.File.stdout().handle, mode);
          }
          fn queryLayout() void {
            _ = GetConsoleScreenBufferInfo(std.Io.File.stdout().handle, &info);
          }`,
      },
      {
        name: "Windows probe cannot directly write output",
        path: "src/ui/terminal/terminal.zig",
        accepted: false,
        source: `const std = @import("std");
          fn queryLayout() !void {
            try std.Io.File.stdout().writeStreamingAll(io, "unowned");
          }`,
      },
      {
        name: "detached resume allocation test helper acquires a fixture handle",
        path: "src/ui/transcript/resume_projection.zig",
        accepted: true,
        source: `const std = @import("std");
          fn checkResumeProjectionAllocationFailures() void {
            var source = TranscriptRuntime{ .stdout_file = std.Io.File.stdout() };
          }`,
      },
      {
        name: "test helper exception does not permit terminal delivery",
        path: "src/ui/transcript/resume_projection.zig",
        accepted: false,
        source: `const std = @import("std");
          fn checkResumeProjectionAllocationFailures() !void {
            var source = TranscriptRuntime{ .stdout_file = std.Io.File.stdout() };
            try source.stdout_file.writeStreamingAll(io, "unowned");
          }`,
      },
      {
        name: "terminal probe",
        path: "src/ui/shell_runtime.zig",
        accepted: true,
        source: `const std = @import("std");
          fn queryCursorPosition() !void {
            const stdout = std.Io.File.stdout();
            try stdout.writeStreamingAll(io, "\\x1b[6n");
          }`,
      },
      {
        name: "top-level help TTY capability probe",
        path: "src/main.zig",
        accepted: true,
        source: `const std = @import("std");
          fn stdoutIsTerminal() bool {
            return std.c.isatty(std.posix.STDOUT_FILENO) != 0;
          }`,
      },
      {
        name: "tmux history reset",
        path: "src/ui/shell_runtime.zig",
        accepted: true,
        source: `const std = @import("std");
          fn clearTmuxScreenAndHistory() !void {
            const stdout_file = std.Io.File.stdout();
            try stdout_file.writeStreamingAll(io, "\\x1b[3J");
          }`,
      },
      {
        name: "ordinary file output",
        path: "src/core/files/write.zig",
        accepted: true,
        source: `fn writeFile(file: anytype, bytes: []const u8) !void {
          try file.writeStreamingAll(io, bytes);
        }`,
      },
      {
        name: "local stdout alias",
        path: "src/core/unexpected/local.zig",
        accepted: false,
        source: `const std = @import("std");
          fn leak(bytes: []const u8) !void {
            const output = std.Io.File.stdout();
            try output.writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "stdout function-value alias",
        path: "src/core/unexpected/stdout-function-alias.zig",
        accepted: false,
        source: `const std = @import("std");
          const acquireOutput = std.Io.File.stdout;
          fn leak(bytes: []const u8) !void {
            const output = acquireOutput();
            try output.writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "stderr function-value alias with renamed handle",
        path: "src/core/unexpected/stderr-function-alias.zig",
        accepted: false,
        source: `const std = @import("std");
          const acquireError = std.Io.File.stderr;
          fn leak(bytes: []const u8) !void {
            const diagnostic = acquireError();
            try diagnostic.writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "renamed stored stdout handle",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          const terminalOutput = std.Io.File.stdout();
          fn leak(bytes: []const u8) !void {
            const renamed = terminalOutput;
            try renamed.writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "direct stdout function-value alias call in allowlisted owner",
        path: "src/ui/transcript/runtime.zig",
        accepted: false,
        source: `const std = @import("std");
          const acquireOutput = std.Io.File.stdout;
          fn leak(bytes: []const u8) !void {
            try acquireOutput().writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "stored stdout handle",
        path: "src/core/unexpected/stored.zig",
        accepted: false,
        source: `const std = @import("std");
          const Runtime = struct { stdout_file: std.Io.File = std.Io.File.stdout() };`,
      },
      {
        name: "buffered stdout",
        path: "src/core/unexpected/buffered.zig",
        accepted: false,
        source: `const std = @import("std");
          fn leak() void {
            const output = std.Io.File.stdout();
            var buffer: [64]u8 = undefined;
            _ = std.Io.File.Writer.initStreaming(output, io, &buffer);
          }`,
      },
      {
        name: "fixed descriptor",
        path: "src/core/unexpected/fd.zig",
        accepted: false,
        source: `const std = @import("std");
          fn leak(bytes: []const u8) void {
            _ = std.c.write(std.posix.STDOUT_FILENO, bytes.ptr, bytes.len);
          }`,
      },
      {
        name: "interactive write",
        path: "src/ui/leak.zig",
        accepted: false,
        source: `fn leak(shell: anytype, bytes: []const u8) !void {
          try shell.stdout_file.writeStreamingAll(io, bytes);
        }`,
      },
      {
        name: "debug print",
        path: "src/core/unexpected/debug.zig",
        accepted: false,
        source: `const std = @import("std");
          fn leak() void { std.debug.print("leak", .{}); }`,
      },
      {
        name: "daemon idle warning exception cannot write stdout",
        path: "src/core/daemon/server.zig",
        accepted: false,
        source: `fn run() !void {
          try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), warning);
        }`,
      },
      {
        name: "blob warning exception cannot write arbitrary bytes",
        path: "src/core/host/queries.zig",
        accepted: false,
        source: `fn openStorage() !void {
          try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), frame.bytes);
        }`,
      },
      {
        name: "test runner ownership is function scoped",
        path: "src/test_runner.zig",
        accepted: false,
        source: `fn unrelated() void { std.debug.print("leak", .{}); }`,
      },
      {
        name: "production write after an early test and misleading braces",
        path: "src/ui/daemon_input.zig",
        accepted: false,
        source: `test "a test before production" { const ignored = "}"; }
          fn route(app: anytype) !void {
            // } closes nothing
            const ignored = "}";
            try app.shell.stdout_file.writeStreamingAll(io, bytes);
          }`,
      },
      {
        name: "computer helper sends only its protocol frame and delimiter",
        path: "src/computer_helper/server.zig",
        accepted: true,
        source: `fn send() !void {
          try std.Io.File.stdout().writeStreamingAll(self.io, frame);
          try std.Io.File.stdout().writeStreamingAll(self.io, "\\n");
        }`,
      },
      {
        name: "protocol transport exception cannot write another payload",
        path: "src/computer_helper/server.zig",
        accepted: false,
        source: `fn send() !void {
          try std.Io.File.stdout().writeStreamingAll(self.io, screen.bytes);
        }`,
      },
      {
        name: "dedicated helper main cannot write arbitrary frame bytes",
        path: "src/computer_helper/main.zig",
        accepted: false,
        source: `fn main() !void {
          try std.Io.File.stdout().writeStreamingAll(init.io, frame.bytes);
        }`,
      },
      {
        name: "exported test runner diagnostic is attributed to its actual body",
        path: "src/test_runner.zig",
        accepted: true,
        source: `export fn runner_test_run() void {
          std.debug.print("failed with error.{t}\\n", .{err});
        }`,
      },
      {
        name: "renamed stored terminal field",
        path: "src/ui/daemon_input.zig",
        accepted: false,
        source: `fn route(app: anytype) !void {
          const output = app.shell.stdout_file;
          try output.writeStreamingAll(io, bytes);
        }`,
      },
      {
        name: "stored terminal method value alias",
        path: "src/ui/daemon_surfaces.zig",
        accepted: false,
        source: `fn route(app: anytype) !void {
          const emit = app.shell.stdout_file.writeStreamingAll;
          try emit(io, bytes);
        }`,
      },
      {
        name: "acquisition-only owner cannot chain a multiline write",
        path: "src/core/app/daemon_app.zig",
        accepted: false,
        source: `fn init_with_backend() !void {
          try std.Io.File.stdout()
            .writeStreamingAll(io, bytes);
        }`,
      },
      {
        name: "detail fixture helper only acquires detached handle",
        path: "src/ui/daemon_render.zig",
        accepted: true,
        source: `fn detailTestShell() transcript_runtime.TranscriptRuntime {
          return .{ .stdout_file = std.Io.File.stdout() };
        }`,
      },
      {
        name: "detail fixture helper cannot deliver terminal bytes",
        path: "src/ui/daemon_render.zig",
        accepted: false,
        source: `fn detailTestShell() !void {
          try std.Io.File.stdout().writeStreamingAll(io, bytes);
        }`,
      },
    ];

    for (const fixture of fixtures) {
      const result = runFixture(fixture);
      if (fixture.accepted) {
        expect(result.status, fixture.name).toBe(0);
        expect(result.stdout).toContain("frame_commit=1");
      } else {
        expect(result.status, fixture.name).not.toBe(0);
        expect(result.stderr).toContain(`unclassified_direct_write ${fixture.path}`);
      }
    }
  });

  test("requires exactly one normal interactive frame commit", () => {
    for (const writes of [0, 2]) {
      const root = mkdtempSync(join(tmpdir(), "reirin-direct-write-audit-"));
      try {
        if (writes > 0) writeFrameCommit(root, writes);
        const result = spawnSync("bun", [auditScript, "--repo-root", root], {
          cwd: repoRoot,
          encoding: "utf8",
        });
        expect(result.status).not.toBe(0);
        expect(result.stderr).toContain(`frame_commit expected=1 actual=${writes}`);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    }
  });

  test("keeps one render-request authority and no obsolete scheduler", () => {
    const sources = zigSources(join(repoRoot, "src"));
    const obsoleteSymbols = [
      "force_footer_redraw",
      "pending_frame_invalidations",
      "ResizeCoordinator",
      "RenderHooks",
      "redrawNow",
      "checkResizeAndRedraw",
      "renderFrameIfAdmitted",
      "loopRenderFrame",
      "takePendingFrameInvalidations",
      "drainFrameInvalidation",
    ];

    for (const symbol of obsoleteSymbols) {
      const hits = sources
        .filter(({ source }) => source.includes(symbol))
        .map(({ path }) => path);
      expect(hits, symbol).toEqual([]);
    }

    expect(existsSync(join(repoRoot, "src", "ui", "input", "submission.zig"))).toBe(false);

    const flushFiles = sources
      .filter(({ source }) => source.includes("flush_frame("))
      .map(({ path }) => path);
    expect(flushFiles).toEqual([
      "src/core/app/daemon_app.zig",
      "src/ui/daemon_render.zig",
    ]);

    const controller = sources.find(
      ({ path }) => path === "src/core/app/daemon_app.zig",
    )!.source;
    expect(controller.match(/Renderer\.flush_frame_within_budget\(self\)/g) ?? []).toHaveLength(1);

    const renderer = sources.find(
      ({ path }) => path === "src/ui/daemon_render.zig",
    )!.source;
    const productionRenderer = productionZig(renderer);
    expect(productionRenderer.match(/pub fn flush_frame\(/g) ?? []).toHaveLength(1);
    expect(productionRenderer.match(/pub fn flush_frame_within_budget\(/g) ?? []).toHaveLength(1);
    // The stream-budget entry point must delegate to the one ordinary frame
    // authority instead of introducing a second commit path.
    const budgetWrapper = zigFunctionBodies(renderer).find((fn) => fn.name === "flush_frame_within_budget")?.body ?? "";
    expect(budgetWrapper).toMatch(/if \([^\n]+\) return/);
    expect(budgetWrapper).toContain("flush_frame(app)");
    assertRenderAuthority(sources);
  });

  test("rejects actual-body render authority bypasses, not just symbol decoys", () => {
    const sources = zigSources(join(repoRoot, "src"));
    expect(() => assertRenderAuthority(sources)).not.toThrow();
    const renderer = "src/ui/daemon_render.zig";
    const input = "src/ui/daemon_input.zig";
    const surfaces = "src/ui/daemon_surfaces.zig";
    const changeBody = (source: string, name: string, body: string): string => {
      const fn = zigFunctionBodies(source).find((candidate) => candidate.name === name)!;
      return source.slice(0, fn.end - fn.body.length) + body + source.slice(fn.end);
    };
    const fixtures: Array<{ name: string; path: string; change: (source: string) => string }> = [
      {
        name: "budget call exists only in a comment and a test",
        path: renderer,
        change: (source) => changeBody(source, "flush_frame_within_budget", `
          if (deferred_stream_frame_due_ms(app) != null) return false;
          // return flush_frame(app);
          return false;
        `) + '\ntest "decoy" { _ = flush_frame(app); }\n',
      },
      {
        name: "budget call exists only in a string",
        path: renderer,
        change: (source) => changeBody(source, "flush_frame_within_budget", `
          if (deferred_stream_frame_due_ms(app) != null) return false;
          const decoy = "flush_frame(app)";
          return false;
        `),
      },
      {
        name: "unreachable ordinary delegation",
        path: renderer,
        change: (source) => changeBody(source, "flush_frame_within_budget", `
          if (deferred_stream_frame_due_ms(app) != null) return false;
          return false;
          return flush_frame(app);
        `),
      },
      {
        name: "second writer hidden behind the first nested closing brace",
        path: renderer,
        change: (source) => changeBody(source, "flush_frame_within_budget", `
          if (deferred_stream_frame_due_ms(app) != null) return false;
          { const harmless = "}"; }
          _ = render_engine.frame_builder.buildAndFlushFrame(app);
          return flush_frame(app);
        `),
      },
      {
        name: "production duplicate after an interleaved test",
        path: renderer,
        change: (source) => source + '\ntest "decoy" {}\npub fn flush_frame(app: *App) !bool { return true; }\n',
      },
      ...[
        [input, "Renderer.flush_frame\n(app)"],
        [input, "Renderer.flush_frame_within_budget(app)"],
        [input, "app.commit_frame()"],
        [input, "app.shell.render_requests.beginAttempt()"],
        [input, "app.shell.frameSink()"],
        [input, "app_lifecycle.writeLifecycleTerminalBytes(&app.shell, &app.metrics, bytes)"],
        [surfaces, "Renderer.flush_frame"],
        [surfaces, "render_engine.frame_builder.buildAndFlushFrame"],
        [surfaces, "render_crew(app, sample)"],
        [surfaces, "render_crew_screen(app, sample)"],
        [surfaces, "app_lifecycle.writeLifecycleTerminalBytes(&app.shell, &app.metrics, bytes)"],
      ].map(([path, expression]) => ({
        name: `second entry or function-value alias: ${expression}`,
        path: path!,
        change: (source: string) => source + `\nfn bypass(app: *App) !void { const second_writer = ${expression}; }\n`,
      })),
      {
        name: "crew branch invokes an unrelated painter",
        path: renderer,
        change: (source) => source.replace("Surfaces.render_crew(app, sample)", "Surfaces.other_painter(app, sample)"),
      },
      {
        name: "crew screen delivers arbitrary bytes instead of prepared frame",
        path: surfaces,
        change: (source) => source.replace("&app.metrics, frame.bytes)", "&app.metrics, bytes)"),
      },
      {
        name: "approval screen delivers arbitrary bytes instead of prepared screen",
        path: renderer,
        change: (source) => source.replace("&app.metrics, screen.bytes)", "&app.metrics, bytes)"),
      },
      {
        name: "notification bell cannot become a second frame writer",
        path: "src/core/app/daemon_app.zig",
        change: (source) => changeBody(source, "emit_bell", `
          const self: *App = @ptrCast(@alignCast(raw));
          app_lifecycle.writeLifecycleTerminalBytes(&self.shell, &self.metrics, frame.bytes) catch {};
        `),
      },
      {
        name: "clipboard encoder cannot flush arbitrary frame bytes",
        path: input,
        change: (source) => changeBody(source, "write_osc52", "try writer.writeAll(bytes);"),
      },
      {
        name: "clipboard owner cannot bypass the OSC52 encoder",
        path: input,
        change: (source) => changeBody(source, "copy_osc52", `
          var buffer: [4096]u8 = undefined;
          var output = std.Io.File.stdout().writer(io_mod.getIo(), &buffer);
          try output.interface.writeAll(bytes);
          output.interface.flush() catch return error.CopyFailed;
          return true;
        `),
      },
      {
        name: "shutdown receipt cannot become an arbitrary frame writer",
        path: "src/core/app/daemon_app.zig",
        change: (source) => source.replace("&self.metrics, receipt)", "&self.metrics, frame.bytes)"),
      },
      {
        name: "resume failure must release terminal before stderr output",
        path: "src/core/app/daemon_app.zig",
        change: (source) => source.replace(/self\.release_terminal\(\);(\s*const busy = )/, "self.keep_terminal();$1"),
      },
    ];
    for (const fixture of fixtures) {
      const mutated = sources.map((file) => file.path === fixture.path ? { ...file, source: fixture.change(file.source) } : file);
      expect(mutated.find((file) => file.path === fixture.path)!.source, fixture.name)
        .not.toBe(sources.find((file) => file.path === fixture.path)!.source);
      expect(() => assertRenderAuthority(mutated), fixture.name).toThrow();
    }
  });
});
