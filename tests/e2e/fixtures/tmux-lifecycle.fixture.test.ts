import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";

// Only the parent regression supplies this environment; ordinary test discovery
// must not create a session or register the deliberately failing timeout test.
const mode = process.env.TMUX_LIFECYCLE_MODE;
const root = process.env.TMUX_LIFECYCLE_ROOT;

async function waitForFile(path: string): Promise<void> {
  // This handshake crosses real Bun/tmux processes; fake timers cannot advance
  // the other process or deliver its filesystem writes.
  const deadline = Date.now() + 10_000;
  while (!existsSync(path) || readFileSync(path, "utf8").length === 0) {
    if (Date.now() >= deadline) throw new Error(`Lifecycle fixture did not receive ${path}`);
    await Bun.sleep(10);
  }
}

function reportReady(report: { name: string; appPid: number; harnessPid: number; createReturned?: boolean }): void {
  const temporaryPath = join(root!, "ready.json.tmp");
  writeFileSync(temporaryPath, JSON.stringify(report));
  renameSync(temporaryPath, join(root!, "ready.json"));
}

if (process.argv[2] === "tmux-wrapper") {
  if (!root || !process.env.TMUX_LIFECYCLE_REAL_TMUX) {
    throw new Error("Missing lifecycle wrapper configuration");
  }
  const args = process.argv.slice(3);
  const result = spawnSync(process.env.TMUX_LIFECYCLE_REAL_TMUX, args, { stdio: "inherit" });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status ?? 1);
  const createIndex = args.indexOf("new-session");
  if (createIndex !== -1 && mode === "create-failure") {
    const nameIndex = args.indexOf("-s", createIndex);
    if (nameIndex === -1) throw new Error("Lifecycle new-session did not specify a name");
    await waitForFile(join(root, "app.pid"));
    reportReady({
      name: args[nameIndex + 1],
      appPid: Number(readFileSync(join(root, "app.pid"), "utf8")),
      harnessPid: Number(process.env.TMUX_LIFECYCLE_HARNESS_PID),
    });
    await waitForFile(join(root, "release"));
    console.error("lifecycle injected new-session failure after real creation");
    process.exit(47);
  }
} else if (mode && root) {
  async function launch(): Promise<void> {
    if (!mode) throw new Error("Missing lifecycle fixture mode");
    const callerSignal = mode === "caller-SIGINT" || mode === "caller-on-SIGINT" ? "SIGINT"
      : mode === "caller-SIGTERM" || mode === "caller-on-SIGTERM" ? "SIGTERM" : undefined;
    const stopped = Promise.withResolvers<void>();
    const stop = () => stopped.resolve();
    if (callerSignal) {
      if (mode.startsWith("caller-on-")) process.on(callerSignal, stop);
      else process.once(callerSignal, stop);
    }
    // The PATH wrapper must not initialize tmux-helpers: its module-level tmux
    // version probe would invoke this wrapper recursively before reaching it.
    const { TmuxSession } = await import("../tmux-helpers");
    process.env.TMUX_LIFECYCLE_HARNESS_PID = String(process.pid);
    const creating = TmuxSession.create({
      cmd: `/bin/sh -c 'printf "%s\\n" "$$" > "$TMUX_LIFECYCLE_APP_PID"; exec /bin/sleep 120'`,
      socketName: process.env.TMUX_LIFECYCLE_SOCKET,
      startupWaitMs: mode === "SIGTERM" ? 60_000 : 0,
      env: { TMUX_LIFECYCLE_APP_PID: join(root!, "app.pid") },
    });
    if (mode === "SIGTERM") {
      await waitForFile(join(root!, "app.pid"));
      const names = execFileSync("tmux", [
        ...(process.env.TMUX_LIFECYCLE_SOCKET ? ["-L", process.env.TMUX_LIFECYCLE_SOCKET] : []),
        "list-sessions", "-F", "#{session_name}",
      ], { encoding: "utf8" }).trim().split("\n").filter(name => name.startsWith(`reirin-test-${process.pid}-`));
      if (names.length !== 1) throw new Error(`Expected one pending owned session, got ${names}`);
      reportReady({
        name: names[0],
        appPid: Number(readFileSync(join(root!, "app.pid"), "utf8")),
        harnessPid: process.pid,
        createReturned: false,
      });
      await creating;
      throw new Error("Pending-create fixture unexpectedly returned before SIGTERM");
    }
    const session = await creating;
    await waitForFile(join(root!, "app.pid"));
    reportReady({
      name: session.name,
      appPid: Number(readFileSync(join(root!, "app.pid"), "utf8")),
      harnessPid: process.pid,
      createReturned: true,
    });
    if (callerSignal) {
      // A real external signal needs a live platform event loop; fake timers
      // cannot keep this independent Bun process available to the parent.
      const keepAlive = setInterval(() => {}, 60_000);
      try {
        await stopped.promise;
      } finally {
        clearInterval(keepAlive);
        process.removeListener(callerSignal, stop);
        // Cross a genuine async boundary: forced process.exit in the helper
        // would suppress this awaited caller finally and its durable marker.
        await Bun.sleep(1);
        writeFileSync(join(root!, "caller-finally"), `${callerSignal}\n`);
      }
      return;
    }
    await waitForFile(join(root!, "release"));
    if (mode === "cleanup-retry") {
      const wrapper = process.env.TMUX_LIFECYCLE_WRAPPER;
      if (!wrapper) throw new Error("Missing lifecycle cleanup wrapper path");
      // Ownership snapshots PATH, so hide the executable itself rather than
      // changing process.env. The private PATH has no system-tmux fallback.
      renameSync(wrapper, `${wrapper}.unavailable`);
      try {
        let failure: unknown;
        try { await session.kill(); } catch (error) { failure = error; }
        if (!failure) throw new Error("Cleanup unexpectedly succeeded with no tmux executable");
        writeFileSync(join(root!, "cleanup-failed.tmp"), String(failure));
        renameSync(join(root!, "cleanup-failed.tmp"), join(root!, "cleanup-failed"));
        await waitForFile(join(root!, "retry"));
      } finally {
        renameSync(`${wrapper}.unavailable`, wrapper);
      }
      await session.kill();
      writeFileSync(join(root!, "retry-complete"), "explicit retry completed\n");
      // Keep the harness alive so the parent verifies the second kill itself,
      // not a later process-exit cleanup that could conceal a failed retry.
      await waitForFile(join(root!, "finish"));
    }
    // Other modes intentionally never call session.kill(): they exercise exit
    // ownership cleanup, not happy-path teardown in the test harness.
  }

  if (mode === "test-timeout") {
    // Static bun:test imports fail in the direct Bun modes outside its runner;
    // only the timeout mode intentionally loads this test-runner boundary.
    const { test } = await import("bun:test");
    test("owned tmux application outlives the test body until its timeout", async () => {
      await launch();
      await Promise.withResolvers<never>().promise;
    }, 5_000);
  } else {
    await launch();
    if (mode === "unhandled-failure") {
      throw new Error("lifecycle deliberate unhandled failure");
    }
    if (mode === "process-exit") process.exit(23);
    if (mode === "SIGINT" || mode === "SIGTERM") {
      throw new Error("Signal fixture unexpectedly received a release file");
    }
    if (mode !== "normal-exit" && mode !== "already-absent" && mode !== "cleanup-retry" && mode !== "caller-SIGINT" && mode !== "caller-SIGTERM" && mode !== "caller-on-SIGINT" && mode !== "caller-on-SIGTERM") throw new Error(`Unexpected lifecycle mode: ${mode}`);
  }
}
