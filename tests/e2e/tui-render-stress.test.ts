import { readTelemetry } from "./telemetry-log";
import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, unlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import {
  assertPaneContains,
  assertSingleFooter,
  assertTraceInvariants,
  visibleText,
} from "./tui-render-assertions";
import {
  composerContains,
  debugArgs,
  FAKE_PROVIDER_MODEL,
  hasEmptyComposer,
  TmuxSession,
  tmuxAvailable,
  writeFakeProviderSettings,
  writeTestConfig,
} from "./tmux-helpers";

const SKIP = !tmuxAvailable();
const TIMEOUT = 45_000;
const RUNS = 4;
const TRACE_SCOPES = "paint,render,scroll,footer.clean,input";

let session: TmuxSession | null = null;
const workDirs: string[] = [];

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  for (const dir of workDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

function longInput(run: number): string {
  const parts = [`render stress run ${run}`];
  for (let i = 0; i < 24; i++) {
    parts.push(`wrap_${run}_${i}_abcdefghijklmnopqrstuvwxyz`);
  }
  parts.push(`tail_${run}_visible`);
  return parts.join(" ");
}

async function launch(
  run: number,
  width: number,
  height: number,
): Promise<{ session: TmuxSession; tracePath: string }> {
  const workDir = mkdtempSync(join(tmpdir(), `reirin-render-stress-${run}-`));
  workDirs.push(workDir);
  const home = join(workDir, "home");
  mkdirSync(home);
  // Configured provider without a stored credential: the TUI starts with no model access.
  writeFakeProviderSettings(home, {
    providerDefinition: () => ({
      protocol: "openai-chat-completions",
      base_url: "http://127.0.0.1:9/v1",
      auth: { type: "bearer" },
      model_metadata: { [FAKE_PROVIDER_MODEL]: { context_window: 200_000 } },
    }),
  });
  unlinkSync(join(home, ".reirin", "credentials.json"));
  writeTestConfig(home, { disable_keychain: true, skip_onboarding: true });
  const tracePath = join(workDir, "telemetry.jsonl");

  const s = await TmuxSession.create({
    cmd: [REIRIN_BIN, ...debugArgs({ logLevel: "debug", telemetryLog: tracePath, logScopes: TRACE_SCOPES })]
      .map(arg => `'${arg.replaceAll("'", "'\\''")}'`).join(" "),
    cwd: workDir,
    width,
    height,
    env: { HOME: home },
  });
  await s.waitForComposer(10_000);
  return { session: s, tracePath };
}

async function waitForVisibleText(
  session: TmuxSession,
  token: string,
  timeoutMs: number,
): Promise<string> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const pane = await session.capturePane();
    if (visibleText(pane).includes(visibleText(token))) return pane;
    await new Promise((resolve) => setTimeout(resolve, 500));
  }
  const final = await session.capturePane();
  throw new Error(`Timed out waiting for visible text ${token} after ${timeoutMs}ms.\nPane contents:\n${final}`);
}

describe.skipIf(SKIP)("tui: render stress", () => {
  test(
    "long input, resize, and local transcript writes keep one valid footer",
    async () => {
      const failures: string[] = [];

      for (let run = 0; run < RUNS; run++) {
        const width = 82 + run * 10;
        const height = 26 + run * 3;
        const launched = await launch(run, width, height);
        session = launched.session;

        const firstPrompt = `visible_user_prompt_${run}`;
        await session.sendText(firstPrompt);
        await session.waitForText("The configured provider credential is unavailable", 5_000);

        const tailToken = `tail_${run}_visibl`;
        await session.sendKeys(`-l '${longInput(run)}'`);
        await waitForVisibleText(session, tailToken, 5_000);

        await session.resizeWindow(62, 24);
        await session.resizeWindow(118, 36);
        await session.resizeWindow(width, height);

        const inputPane = await waitForVisibleText(session, tailToken, 5_000);
        assertPaneContains(inputPane, tailToken, failures, `run ${run}`);

        await session.sendKeys("C-u");
        await session.sendText("/help");
        await session.waitForPane(
          (pane) =>
            /Commands \d+/.test(pane) &&
            pane.split("\n").some(
              (row) => row.includes("/help") && row.includes("show available slash commands"),
            ),
          5_000,
        );
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("enter open"), 5_000);
        await session.sendText("/status");
        await session.waitForText(/^ +Permissions +\S/m, 5_000);
        const unknownCommand = `/unknown-render-stress-${run} local transcript notice`;
        await session.sendLiteralText(unknownCommand);
        await session.waitForPane(
          (pane) => composerContains(pane, unknownCommand),
          5_000,
        );
        await Bun.sleep(100);
        const unmatchedPane = await session.capturePane();
        if (unmatchedPane.includes("no matching slash commands")) {
          failures.push(`run ${run}: unmatched slash input kept an empty picker row`);
        }
        await session.sendKeys("C-u");
        await session.waitForPane(hasEmptyComposer, 5_000);

        const grid = await session.capturePaneGrid();
        assertSingleFooter(grid, failures, `run ${run}`);

        const trace = readTelemetry(launched.tracePath).logs;
        assertTraceInvariants(trace, failures, `run ${run}`);

        await session.sendText("/quit");
        const exited = await session.waitForSessionEnd();
        if (!exited) failures.push(`run ${run}: /quit did not exit`);
        session = null;
      }

      expect(failures).toEqual([]);
    },
    TIMEOUT,
  );
});
