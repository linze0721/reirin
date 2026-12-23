import { expect, test } from "bun:test";
import { execFileSync, spawnSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import {
  buildObservedCommand,
  debugArgs,
  heldFakeProviderFinalText,
  isComposerLine,
  isEmptyComposerLine,
  isFullTranscriptOpen,
  isVolatileTokenStatusRow,
  paneExitMatches,
  parseSingleChildPid,
  startFakeProvider,
  shellQuote,
  TmuxSession,
  tmuxAvailable,
  writeTestConfig,
} from "./tmux-helpers";

import { defaultTestHome, inheritedEnv, REIRIN_BIN } from "../evals/eval-helpers";
import { daemonRuntimeDir } from "./daemon-helpers";
import { readSessionEvents, sessionEventsPath } from "./session-fixtures";

const tmuxTest = test.skipIf(!tmuxAvailable());

test("session fixture readers follow each tree-head and fail closed on an invalid head", () => {
  const dir = mkdtempSync(join(tmpdir(), "reirin-event-reader-"));
  try {
    writeFileSync(join(dir, "events.jsonl"), "linear\n");
    expect(readSessionEvents(dir).toString()).toBe("linear\n");
    writeFileSync(join(dir, "tree-1.jsonl"), "selected ancestor\n");
    writeFileSync(join(dir, "tree-head"), "1\n");
    expect(readSessionEvents(dir).toString()).toBe("selected ancestor\n");
    writeFileSync(join(dir, "tree-2.jsonl"), "selected sibling\n");
    writeFileSync(join(dir, "tree-head"), "2\n");
    expect(readSessionEvents(dir).toString()).toBe("selected sibling\n");
    expect(sessionEventsPath(dir)).toBe(join(dir, "tree-2.jsonl"));
    writeFileSync(join(dir, "tree-head"), "3\n");
    expect(() => readSessionEvents(dir)).toThrow();
    for (const head of ["", "0\n", "1", "../1\n", "18446744073709551616\n", `${"0".repeat(32)}1\n`]) {
      writeFileSync(join(dir, "tree-head"), head);
      expect(() => readSessionEvents(dir)).toThrow("Invalid session tree head");
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("pane exit matching requires the expected observed status", () => {
  expect(paneExitMatches({ dead: false, status: null }, 0)).toBe(false);
  expect(paneExitMatches({ dead: true, status: null }, 0)).toBe(false);
  expect(paneExitMatches({ dead: true, status: 0 }, 0)).toBe(true);
  expect(paneExitMatches({ dead: true, status: 1 }, 0)).toBe(false);
  expect(paneExitMatches({ dead: true, status: 37 }, 37)).toBe(true);
});

test("launched process PID parsing requires one direct child", () => {
  expect(parseSingleChildPid("31415\n", 27182)).toBe(31415);
  expect(() => parseSingleChildPid("", 27182)).toThrow(
    "tmux pane process 27182 has 0 direct children",
  );
  expect(() => parseSingleChildPid("31415\n31416\n", 27182)).toThrow(
    "tmux pane process 27182 has 2 direct children",
  );
  expect(() => parseSingleChildPid("not-a-pid\n", 27182)).toThrow(
    "invalid child PID",
  );
});

test("fake provider model catalog remains opt-in by default", async () => {
  const provider = startFakeProvider([]);
  try {
    const response = await fetch(`${provider.baseUrl}/models`);
    expect(response.status).toBe(404);
    expect(await response.text()).toBe("not found");
    expect(provider.modelCatalogRequests).toEqual([]);
    expect(provider.unexpectedRequests).toEqual([{ method: "GET", path: "/v1/models" }]);
    expect(provider.requestCount()).toBe(0);
  } finally {
    provider.stop();
  }
});

test("held gateway response disposes before it is requested", async () => {
  const held = heldFakeProviderFinalText();

  held.dispose();
  held.dispose();

  expect(await held.response.text()).toBe("");
});

test("unrequested held gateway response does not keep Bun alive", () => {
  const helperUrl = pathToFileURL(join(import.meta.dir, "tmux-helpers.ts")).href;
  const result = spawnSync(
    process.execPath,
    [
      "-e",
      `import { heldFakeProviderFinalText } from ${JSON.stringify(helperUrl)}; ` +
      "const held = heldFakeProviderFinalText(); held.dispose();",
    ],
    { encoding: "utf8", timeout: 1_000 },
  );

  expect(result.error).toBeUndefined();
  expect(result.status).toBe(0);
  expect(result.stderr).toBe("");
});

test("held gateway response disposes after its stream starts", async () => {
  const held = heldFakeProviderFinalText();
  const reader = held.response.body!.getReader();

  expect((await reader.read()).done).toBe(false);
  held.dispose();
  held.dispose();

  expect((await reader.read()).done).toBe(true);
});

test("volatile token status rows stay narrowly classified", () => {
  expect(isVolatileTokenStatusRow("  0s  5 tokens out  ~10 from you")).toBe(true);
  expect(isVolatileTokenStatusRow("  1m 2s  3k tokens out  1.2k from you")).toBe(true);
  expect(isVolatileTokenStatusRow("  2h 03m  5 tokens out")).toBe(true);
  expect(isVolatileTokenStatusRow("  4s  5 tokens out  ~4 from you  640 cache read  80 cache write")).toBe(true);
  expect(isVolatileTokenStatusRow("  4s  0 tokens out  0 cache write")).toBe(true);
  expect(isVolatileTokenStatusRow("• Answering  0:12  esc esc to interrupt")).toBe(false);
  expect(isVolatileTokenStatusRow("ordinary output  5 tokens out  ~10 from you")).toBe(false);
  expect(isVolatileTokenStatusRow("  0s 5 tokens out")).toBe(false);
});

test("composer lines require the quiet rail", () => {
  expect(isComposerLine("│")).toBe(true);
  expect(isComposerLine("│ draft")).toBe(true);
  expect(isComposerLine("│↑second line")).toBe(true);
  expect(isEmptyComposerLine("│   ")).toBe(true);
  expect(isEmptyComposerLine("│ draft")).toBe(false);
  expect(isComposerLine("❯ /clear")).toBe(false);
  expect(isComposerLine("  ❯ 1. Yes")).toBe(false);
  expect(isComposerLine("││")).toBe(false);
});

test("full transcript detection requires a pinned locale-matched header and close or back hint", () => {
  for (const [header, scroll, close, back] of [
    ["Transcript  Session", "↑↓ scroll", "esc close", "esc back"],
    ["完整记录  会话", "↑↓ 滚动", "esc 关闭", "esc 返回"],
    ["全記録  セッション", "↑↓ スクロール", "esc 閉じる", "esc 戻る"],
  ]) {
    for (const gap of ["  ", "     "]) {
      expect(isFullTranscriptOpen(`${header}\nbody\n${scroll}${gap}${close}${gap}entries 1–2 / 2`)).toBe(true);
    }
    expect(isFullTranscriptOpen(`${header}\nbody\n${scroll}  ${back}`)).toBe(true);
    expect(isFullTranscriptOpen(`${header}\nbody`)).toBe(false);
    expect(isFullTranscriptOpen(`ordinary output\n${header}\n${scroll}  ${close}`)).toBe(false);
  }
  for (const header of ["Agent  Worker", "Turn 3  Request", "智能体  子任务", "轮次 3  请求", "エージェント  作業", "ターン 3  要求"]) {
    const hint = /^[A-Z]/.test(header) ? "esc back" : /^[智能轮]/.test(header) ? "esc 返回" : "esc 戻る";
    expect(isFullTranscriptOpen(`${header}\n↑↓ scroll  ${hint}`)).toBe(true);
  }
  expect(isFullTranscriptOpen("Transcript  Session\n↑↓ 滚动  esc 关闭")).toBe(false);
  expect(isFullTranscriptOpen("Transcript  Session\nCancel Turn 3? y/n")).toBe(false);
});

test("observed command keeps wrapper signal diagnostics out of captured stderr", () => {
  const root = mkdtempSync(join(tmpdir(), "reirin-observed-command-"));
  const stderrPath = join(root, "reirin.stderr");
  const exitStatusPath = join(root, "exit-status");

  try {
    for (const shellPath of ["/bin/sh", "/bin/dash"].filter(existsSync)) {
      const observedCommand = buildObservedCommand(
        `/bin/sh -c 'printf "reirin stderr\\n" >&2; kill -TERM $$'`,
        stderrPath,
        exitStatusPath,
      ).replaceAll("/bin/sh", shellPath);
      const result = spawnSync(shellPath, ["-c", observedCommand], {
        encoding: "utf8",
      });

      expect(result.status).toBe(143);
      expect(readFileSync(stderrPath, "utf8")).toBe("reirin stderr\n");
      expect(readFileSync(exitStatusPath, "utf8")).toBe("143\n");
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

tmuxTest("tmux launch passes explicit values and ignores the shared server's stale environment", async () => {
  const socketName = `reirin-env-isolation-${process.pid}-${Date.now()}`;
  const root = mkdtempSync(join(tmpdir(), "reirin-tmux-env-isolation-"));
  const probePath = join(root, "probe.mjs");
  const resultPath = join(root, "result.json");
  const key = "TMUX_HELPER_SECRET";
  const staleValue = "stale-tmux-helper-secret";

  let session: TmuxSession | undefined;
  try {
    execFileSync(
      "tmux",
      ["-L", socketName, "new-session", "-d", "-s", "reirin-stale-env-seed", "sleep 60"],
      { env: { ...inheritedEnv(), [key]: staleValue }, stdio: "pipe" },
    );

    const explicitValue = "explicit-auth-sentinel";
    writeFileSync(
      probePath,
      `await Bun.write(${JSON.stringify(resultPath)}, JSON.stringify({ value: process.env[${JSON.stringify(key)}] ?? null }));\n` +
        "await Bun.sleep(5_000);\n",
    );
    session = await TmuxSession.create({
      cmd: `${process.execPath} ${probePath}`,
      startupWaitMs: 200,
      socketName,
      env: { [key]: explicitValue },
    });

    const resultDeadline = Date.now() + 5_000;
    while (!existsSync(resultPath) && Date.now() < resultDeadline) {
      await Bun.sleep(25);
    }
    expect(existsSync(resultPath)).toBe(true);
    expect(JSON.parse(readFileSync(resultPath, "utf8"))).toEqual({ value: explicitValue });
    const sessionEnvironment = execFileSync(
      "tmux",
      ["-L", socketName, "show-environment", "-t", session.name],
      { encoding: "utf8" },
    );
    expect(sessionEnvironment).not.toContain(staleValue);
  } finally {
    await session?.kill();
    try {
      execFileSync("tmux", ["-L", socketName, "kill-session", "-t", "=reirin-stale-env-seed"], {
        stdio: "pipe",
      });
    } catch {}
    rmSync(root, { recursive: true, force: true });
  }
});

tmuxTest("pane environment does not poison a shared tmux server", async () => {
  const socketName = `reirin-pe-${process.pid}-${Date.now().toString(36)}`;
  const root = mkdtempSync(join(tmpdir(), "reirin-tmux-pane-env-isolation-"));
  const seededHome = join(root, "seeded-home");
  const defaultHome = join(root, "default-home");
  const tapePath = join(root, "first session's tape.reirintape");
  const probePath = join(root, "probe.mjs");
  const firstResultPath = join(root, "first.json");
  const secondResultPath = join(root, "second.json");
  const thirdResultPath = join(root, "third.json");
  let first: TmuxSession | undefined;
  let second: TmuxSession | undefined;
  let third: TmuxSession | undefined;

  try {
    writeFileSync(
      probePath,
      `await Bun.write(process.argv[2], JSON.stringify({\n` +
        `  HOME: process.env.HOME ?? null,\n` +
        `  args: process.argv.slice(3),\n` +
        `}));\nawait Bun.sleep(5_000);\n`,
    );

    writeTestConfig(seededHome, { no_update_check: false });
    writeTestConfig(seededHome, { disable_keychain: false });
    first = await TmuxSession.create({
      cmd: [process.execPath, probePath, firstResultPath, ...debugArgs({ record: tapePath })].map(shellQuote).join(" "),
      socketName,
      startupWaitMs: 100,
      env: { HOME: seededHome },
    });
    second = await TmuxSession.create({
      cmd: `${process.execPath} ${probePath} ${secondResultPath}`,
      socketName,
      startupWaitMs: 100,
      env: { HOME: defaultHome },
    });
    third = await TmuxSession.create({
      cmd: `${process.execPath} ${probePath} ${thirdResultPath}`,
      socketName,
      startupWaitMs: 100,
    });

    const resultDeadline = Date.now() + 5_000;
    while (
      (!existsSync(firstResultPath) || !existsSync(secondResultPath) || !existsSync(thirdResultPath)) &&
      Date.now() < resultDeadline
    ) {
      await Bun.sleep(25);
    }
    expect(existsSync(firstResultPath)).toBe(true);
    expect(existsSync(secondResultPath)).toBe(true);
    expect(existsSync(thirdResultPath)).toBe(true);
    expect(JSON.parse(readFileSync(firstResultPath, "utf8"))).toEqual({
      HOME: seededHome,
      args: ["--record", tapePath],
    });
    expect(JSON.parse(readFileSync(secondResultPath, "utf8"))).toEqual({
      HOME: defaultHome,
      args: [],
    });
    expect(JSON.parse(readFileSync(thirdResultPath, "utf8"))).toEqual({
      HOME: defaultTestHome(),
      args: [],
    });
    expect(JSON.parse(readFileSync(join(seededHome, ".reirin", "test.json"), "utf8"))).toMatchObject({
      disable_keychain: false,
      no_update_check: false,
    });
    expect(JSON.parse(readFileSync(join(defaultHome, ".reirin", "test.json"), "utf8"))).toMatchObject({
      disable_keychain: true,
      no_update_check: true,
      update_base_url: "http://127.0.0.1:9",
    });
  } finally {
    await third?.kill();
    await second?.kill();
    await first?.kill();
    rmSync(root, { recursive: true, force: true });
  }
});

tmuxTest("startup gates tolerate missing pane terminfo without changing the application TERM", async () => {
  const socketName = `reirin-gate-term-${process.pid}-${Date.now()}`;
  const paneTerm = "reirin-e2e-missing-terminfo";
  let session: TmuxSession | undefined;
  try {
    execFileSync("tmux", [
      "-L", socketName, "-f", "/dev/null", "new-session", "-d", "-s", "seed", "sleep 60",
    ]);
    execFileSync("tmux", ["-L", socketName, "set-option", "-g", "default-terminal", paneTerm]);
    // Keep gate failures observable even if they precede create's own setup.
    execFileSync("tmux", ["-L", socketName, "set-option", "-gw", "remain-on-exit", "on"]);
    for (const options of [
      { remainOnExit: true },
      { minimumHistoryLines: 10_000 },
      { remainOnExit: true, minimumHistoryLines: 10_000 },
    ]) {
      session = await TmuxSession.create({
        ...options,
        socketName,
        cmd: `/bin/sh -c 'printf "APP_TERM=%s\\n" "$TERM"; sleep 60'`,
        startupWaitMs: 100,
      });
      expect(session.isPaneAlive()).toBe(true);
      const pane = await session.waitForText(`APP_TERM=${paneTerm}`, 5_000);
      expect(pane.split("\n").filter(line => line.trimEnd() === `APP_TERM=${paneTerm}`)).toHaveLength(1);
      expect(pane).not.toContain("APP_TERM=dumb");
      if (options.minimumHistoryLines !== undefined) {
        expect(session.historyLimit()).toBeGreaterThanOrEqual(options.minimumHistoryLines);
      }
      await session.kill();
      session = undefined;
    }
  } finally {
    await session?.kill();
    try {
      execFileSync("tmux", ["-L", socketName, "kill-session", "-t", "=seed"], { stdio: "pipe" });
    } catch {}
  }
});

tmuxTest("minimum history lines survive a fresh tmux server restart", async () => {
  const socketName = `reirin-history-limit-${process.pid}-${Date.now()}`;
  let first: TmuxSession | undefined;
  let session: TmuxSession | undefined;
  try {
    first = await TmuxSession.create({
      cmd: "sleep 60",
      minimumHistoryLines: 100_000,
      socketName,
      startupWaitMs: 0,
    });
    expect(first.historyLimit()).toBe(100_000);
    await first.kill();
    first = undefined;

    session = await TmuxSession.create({
      cmd: "sleep 60",
      minimumHistoryLines: 100_000,
      socketName,
      startupWaitMs: 0,
    });
    expect(session.historyLimit()).toBe(100_000);
  } finally {
    await session?.kill();
    await first?.kill();
  }
});

type LifecycleMode =
  | "normal-exit"
  | "unhandled-failure"
  | "process-exit"
  | "create-failure"
  | "SIGINT"
  | "SIGTERM"
  | "caller-SIGINT"
  | "caller-SIGTERM"
  | "caller-on-SIGINT"
  | "caller-on-SIGTERM"
  | "test-timeout"
  | "already-absent"
  | "cleanup-retry";

function lifecycleProcessAlive(pid: number): boolean {
  if (!Number.isSafeInteger(pid) || pid <= 0) throw new Error(`Invalid lifecycle PID: ${pid}`);
  try {
    process.kill(pid, 0);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ESRCH") return false;
    throw error;
  }
  // A dead orphan can remain a zombie under a container PID 1 that does not
  // reap children. PID existence alone is not evidence that it is running.
  const state = spawnSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf8" });
  if (state.error) throw state.error;
  return state.status === 0 && state.stdout.trim() !== "" && !state.stdout.trim().startsWith("Z");
}

async function waitForLifecycle(condition: () => boolean, description: string): Promise<void> {
  const deadline = Date.now() + 10_000;
  while (!condition()) {
    if (Date.now() >= deadline) throw new Error(`Timed out waiting for ${description}`);
    // These integration handshakes await filesystem/process state in real Bun
    // and tmux subprocesses, which fake timers cannot advance.
    await Bun.sleep(10);
  }
}

async function exerciseHarnessLifecycle(mode: LifecycleMode, customSocket: boolean): Promise<void> {
  // macOS sockaddr_un.sun_path is capped at 104 bytes; /var/folders/.../T/
  // expands under /private/var/folders and overflows with a long suffix.
  const tempBase = process.platform === "darwin" ? "/tmp" : tmpdir();
  const root = mkdtempSync(join(tempBase, "rr-tmux-"));
  const tmuxRoot = join(root, "t");
  mkdirSync(tmuxRoot, { mode: 0o700 });
  const socketName = customSocket ? "lifecycle" : undefined;
  const prefix = socketName ? ["-L", socketName] : [];
  const env = {
    ...inheritedEnv(),
    TMUX: undefined,
    TMUX_PANE: undefined,
    TMUX_TMPDIR: tmuxRoot,
    TMUX_LIFECYCLE_MODE: mode,
    TMUX_LIFECYCLE_ROOT: root,
    TMUX_LIFECYCLE_SOCKET: socketName,
    TMUX_LIFECYCLE_SENTINEL_PID: join(root, "sentinel.pid"),
  };
  const tmux = (args: string[]) => execFileSync("tmux", [...prefix, ...args], {
    env, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"],
  });
  const sessionExists = (name: string) => spawnSync("tmux", [...prefix, "has-session", "-t", `=${name}`], {
    env, stdio: "pipe",
  }).status === 0;
  const killExactSession = (name: string) => {
    try { tmux(["kill-session", "-t", `=${name}`]); } catch {}
  };
  const sentinelName = "reirin-lifecycle-sentinel";
  let prefixSentinel: string | undefined;
  try {
    // A private TMUX_TMPDIR makes even the no--L/default-server branch safe:
    // neither this test nor its child can select the user's default server.
    tmux(["-f", "/dev/null", "new-session", "-d", "-s", sentinelName,
      `/bin/sh -c 'printf "%s\\n" "$$" > "$TMUX_LIFECYCLE_SENTINEL_PID"; exec sleep 120'`]);
    await waitForLifecycle(() => existsSync(join(root, "sentinel.pid")) && readFileSync(join(root, "sentinel.pid"), "utf8").trim() !== "", "sentinel application PID");
    const sentinelPid = Number(readFileSync(join(root, "sentinel.pid"), "utf8"));
    const sentinelPane = tmux(["display-message", "-p", "-t", `=${sentinelName}:0.0`, "#{pane_id}:#{pane_pid}"]);
    expect(lifecycleProcessAlive(sentinelPid)).toBe(true);

    const fixture = join(import.meta.dir, "fixtures", "tmux-lifecycle.fixture.test.ts");
    const childEnv: Record<string, string | undefined> = { ...env };
    if (mode === "create-failure" || mode === "cleanup-retry") {
      const realTmux = Bun.which("tmux");
      if (!realTmux) throw new Error("tmux disappeared before lifecycle fixture launch");
      const wrapperDir = join(root, "bin");
      mkdirSync(wrapperDir);
      const quote = (value: string) => `'${value.replaceAll("'", "'\\''")}'`;
      writeFileSync(join(wrapperDir, "tmux"),
        `#!/bin/sh\nexec ${quote(process.execPath)} ${quote(fixture)} tmux-wrapper "$@"\n`,
        { mode: 0o755 });
      childEnv.PATH = mode === "cleanup-retry" ? wrapperDir : `${wrapperDir}:${process.env.PATH ?? "/usr/bin:/bin"}`;
      childEnv.TMUX_LIFECYCLE_REAL_TMUX = realTmux;
      childEnv.TMUX_LIFECYCLE_WRAPPER = join(wrapperDir, "tmux");
    }
    const child = Bun.spawn([
      process.execPath,
      ...(mode === "test-timeout" ? ["test"] : []),
      fixture,
    ], { env: childEnv, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const output = Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text()]);
    try {
      const readyPath = join(root, "ready.json");
      await waitForLifecycle(() => existsSync(readyPath) || child.exitCode !== null, "live harness session report");
      if (!existsSync(readyPath)) {
        const [stdout, stderr] = await output;
        throw new Error(`Lifecycle fixture exited before creating its application (${child.exitCode})\n${stdout}\n${stderr}`);
      }
      const ready: { name: string; appPid: number; harnessPid: number; createReturned?: boolean } =
        JSON.parse(readFileSync(readyPath, "utf8"));
      expect(ready.harnessPid).toBe(child.pid);
      expect(child.exitCode).toBeNull();
      expect(sessionExists(ready.name)).toBe(true);
      expect(lifecycleProcessAlive(ready.appPid)).toBe(true);
      if (mode === "SIGTERM") expect(ready.createReturned).toBe(false);
      if (mode === "SIGINT") expect(ready.createReturned).toBe(true);
      const callerSignal = mode === "caller-SIGINT" || mode === "caller-on-SIGINT" ? "SIGINT"
        : mode === "caller-SIGTERM" || mode === "caller-on-SIGTERM" ? "SIGTERM" : undefined;
      if (callerSignal) expect(ready.createReturned).toBe(true);

      if (mode === "already-absent") {
        prefixSentinel = `${ready.name}-sentinel`;
        tmux(["new-session", "-d", "-s", prefixSentinel, "exec sleep 120"]);
        // An absent exact target must not fall back to tmux's prefix matching.
        killExactSession(ready.name);
        await waitForLifecycle(() => !lifecycleProcessAlive(ready.appPid), "explicitly ended fixture application");
      }
      const prefixPane = prefixSentinel
        ? tmux(["display-message", "-p", "-t", `=${prefixSentinel}:0.0`, "#{pane_id}:#{pane_pid}"])
        : undefined;
      if (mode === "SIGINT" || callerSignal === "SIGINT") child.kill("SIGINT");
      else if (mode === "SIGTERM" || callerSignal === "SIGTERM") child.kill("SIGTERM");
      else writeFileSync(join(root, "release"), "release\n");
      if (mode === "cleanup-retry") {
        const failedPath = join(root, "cleanup-failed");
        await waitForLifecycle(() => existsSync(failedPath) || child.exitCode !== null, "explicit kill rejection with missing tmux executable");
        expect(existsSync(failedPath)).toBe(true);
        expect(readFileSync(failedPath, "utf8").length).toBeGreaterThan(0);
        expect(child.exitCode).toBeNull();
        expect(existsSync(childEnv.TMUX_LIFECYCLE_WRAPPER!)).toBe(false);
        expect(existsSync(`${childEnv.TMUX_LIFECYCLE_WRAPPER!}.unavailable`)).toBe(true);
        expect(sessionExists(ready.name)).toBe(true);
        expect(lifecycleProcessAlive(ready.appPid)).toBe(true);
        expect(sessionExists(sentinelName)).toBe(true);
        expect(lifecycleProcessAlive(sentinelPid)).toBe(true);
        writeFileSync(join(root, "retry"), "restore executable and retry\n");
        await waitForLifecycle(() => existsSync(join(root, "retry-complete")) || child.exitCode !== null,
          "second explicit kill after restoring the same executable");
        expect(existsSync(join(root, "retry-complete"))).toBe(true);
        expect(child.exitCode).toBeNull();
        expect(existsSync(childEnv.TMUX_LIFECYCLE_WRAPPER!)).toBe(true);
        await waitForLifecycle(() => !sessionExists(ready.name) && !lifecycleProcessAlive(ready.appPid),
          "owned session and application removal by explicit cleanup retry before harness exit");
        expect(sessionExists(sentinelName)).toBe(true);
        expect(lifecycleProcessAlive(sentinelPid)).toBe(true);
        expect(tmux(["display-message", "-p", "-t", `=${sentinelName}:0.0`, "#{pane_id}:#{pane_pid}"])).toBe(sentinelPane);
        writeFileSync(join(root, "finish"), "finish harness\n");
      }

      await waitForLifecycle(() => child.exitCode !== null, "harness subprocess exit");
      const status = await child.exited;
      const [stdout, stderr] = await output;
      if (mode === "normal-exit" || mode === "already-absent" || mode === "cleanup-retry" || callerSignal) expect(status).toBe(0);
      else if (mode === "process-exit") expect(status).toBe(23);
      else if (mode === "SIGINT") expect(status).toBe(130);
      else if (mode === "SIGTERM") expect(status).toBe(143);
      else {
        expect(status).not.toBe(0);
        if (mode === "unhandled-failure") expect(stderr).toContain("lifecycle deliberate unhandled failure");
        if (mode === "create-failure") expect(stderr).toContain("lifecycle injected new-session failure after real creation");
        if (mode === "test-timeout") expect(`${stdout}\n${stderr}`).toMatch(/timed out/i);
      }
      if (callerSignal) {
        expect(readFileSync(join(root, "caller-finally"), "utf8")).toBe(`${callerSignal}\n`);
      }
      // Assert before finally's emergency cleanup: success cannot be supplied
      // by a manual kill in the outer test process.
      await waitForLifecycle(() => !sessionExists(ready.name) && !lifecycleProcessAlive(ready.appPid),
        "owned session AND application removal by harness cleanup");
      expect(sessionExists(ready.name)).toBe(false);
      expect(lifecycleProcessAlive(ready.appPid)).toBe(false);
      expect(sessionExists(sentinelName)).toBe(true);
      expect(lifecycleProcessAlive(sentinelPid)).toBe(true);
      expect(tmux(["display-message", "-p", "-t", `=${sentinelName}:0.0`, "#{pane_id}:#{pane_pid}"])).toBe(sentinelPane);
      if (prefixSentinel) {
        if (prefixPane === undefined) throw new Error("Missing recorded prefix sentinel pane");
        expect(sessionExists(prefixSentinel)).toBe(true);
        expect(tmux(["display-message", "-p", "-t", `=${prefixSentinel}:0.0`, "#{pane_id}:#{pane_pid}"])).toBe(prefixPane);
        expect(lifecycleProcessAlive(Number(prefixPane.trim().split(":")[1]))).toBe(true);
      }
    } finally {
      if (child.exitCode === null) child.kill("SIGKILL");
      await child.exited;
      // On assertion failure remove only names belonging to this new child,
      // including a partially-created session that never produced a report.
      let names: string[] = [];
      try { names = tmux(["list-sessions", "-F", "#{session_name}"]).trim().split("\n"); } catch {}
      for (const name of names) {
        if (name.startsWith(`reirin-test-${child.pid}-`)) killExactSession(name);
      }
    }
  } finally {
    if (prefixSentinel) killExactSession(prefixSentinel);
    killExactSession(sentinelName);
    rmSync(root, { recursive: true, force: true });
  }
}

for (const customSocket of [false, true]) {
  for (const mode of ["normal-exit", "unhandled-failure", "process-exit", "create-failure", "SIGINT", "SIGTERM", "caller-SIGINT", "caller-SIGTERM", "caller-on-SIGINT", "caller-on-SIGTERM", "test-timeout", "already-absent", "cleanup-retry"] as const) {
    tmuxTest(`harness ${mode} cleans only its session and application on ${customSocket ? "a shared custom socket" : "the private default server"}`,
      () => exerciseHarnessLifecycle(mode, customSocket), 40_000);
  }
}

tmuxTest("onTestFinished stops an isolated-HOME reirin daemon after session kill and HOME removal", async () => {
  if (!existsSync(REIRIN_BIN)) throw new Error("Build this checkout with zig build before running tmux-helpers tests");
  const root = mkdtempSync(join(tmpdir(), "reirin-tmux-daemon-cleanup-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const reportPath = join(root, "daemon.json");
  const childSpec = join(root, "daemon-cleanup.test.ts");
  mkdirSync(home, { recursive: true });
  mkdirSync(workspace, { recursive: true });
  const helperUrl = pathToFileURL(join(import.meta.dir, "tmux-helpers.ts")).href;
  const daemonHelperUrl = pathToFileURL(join(import.meta.dir, "daemon-helpers.ts")).href;
  const runtimeDir = daemonRuntimeDir(home, { ...process.env, HOME: home });
  let recordedPid: number | null = null;
  try {
    writeFileSync(
      childSpec,
      `import { test } from "bun:test";\n` +
      `import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";\n` +
      `import { join } from "node:path";\n` +
      `import { startFakeProvider, TmuxSession } from ${JSON.stringify(helperUrl)};\n` +
      `import { daemonRuntimeDir } from ${JSON.stringify(daemonHelperUrl)};\n` +
      `test("launches reirin in tmux and deletes HOME before onTestFinished", async () => {\n` +
      `  const provider = startFakeProvider([]);\n` +
      `  const home = ${JSON.stringify(home)};\n` +
      `  const workspace = ${JSON.stringify(workspace)};\n` +
      `  const env = provider.env(home, { permission_mode: "ask" });\n` +
      `  const session = await TmuxSession.create({ cwd: workspace, env, isolated: true });\n` +
      `  try {\n` +
      `    await session.waitForComposer(15_000);\n` +
      `    const metaPath = join(daemonRuntimeDir(home, { ...process.env, ...env }), "daemon.json");\n` +
      `    const deadline = Date.now() + 5_000;\n` +
      `    while (!existsSync(metaPath) && Date.now() < deadline) await Bun.sleep(25);\n` +
      `    writeFileSync(${JSON.stringify(reportPath)}, readFileSync(metaPath, "utf8"));\n` +
      `  } finally {\n` +
      `    await session.kill();\n` +
      `    rmSync(home, { recursive: true, force: true });\n` +
      `    provider.stop();\n` +
      `  }\n` +
      `}, 30_000);\n`,
    );

    const result = spawnSync(process.execPath, ["test", childSpec], {
      cwd: import.meta.dir,
      env: { ...process.env, REIRIN_TEST_PRODUCT_EXE: REIRIN_BIN, E2E_DISABLE_DOTENV: "1" },
      encoding: "utf8",
      timeout: 35_000,
    });
    expect(result.status, `${result.stdout}\n${result.stderr}`).toBe(0);
    const meta = JSON.parse(readFileSync(reportPath, "utf8")) as { pid: number };
    recordedPid = meta.pid;
    expect(recordedPid).toBeGreaterThan(1);
    let alive = false;
    try { process.kill(recordedPid, 0); alive = true; } catch {}
    expect(alive).toBe(false);
    expect(existsSync(join(runtimeDir, "daemon.sock"))).toBe(false);
  } finally {
    if (recordedPid !== null) {
      try { process.kill(recordedPid, "SIGKILL"); } catch {}
    }
    rmSync(root, { recursive: true, force: true });
  }
}, 40_000);
