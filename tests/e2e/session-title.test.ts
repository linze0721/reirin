import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runReirin } from "../evals/eval-helpers";
import {
  type FakeProvider,
  fakeProviderFinalText,
  startDynamicFakeProvider,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

// Configured provider bundles declare no title model, so sessions keep the
// title derived from the first prompt and no title side call is ever made.
const PROMPT = "refactor the renderer loop to fix the crash";
const MODEL_TITLE = "Renderer Loop Refactor";

type FixtureRoot = {
  root: string;
  home: string;
  workspace: string;
};

function createFixtureRoot(label: string): FixtureRoot {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `reirin-session-title-${label}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(workspace, { recursive: true });
  return { root, home, workspace: realpathSync(workspace) };
}

// A title response is queued so an unexpected title call would install a
// recognisable model title instead of passing silently.
function startProvider(): FakeProvider {
  return startDynamicFakeProvider(_raw => fakeProviderFinalText("MAIN_ANSWER_OK"), {
    titleResponses: [fakeProviderFinalText(MODEL_TITLE)],
  });
}

function baseEnv(root: FixtureRoot, provider: FakeProvider) {
  return {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    ...provider.env(root.home, {
      language: "en",
      permission_mode: "full-access",
      max_agent_steps: 2,
    }),
  };
}

function sessionTitles(root: FixtureRoot): string[] {
  const sessionsDir = join(root.home, ".reirin", "sessions");
  if (!existsSync(sessionsDir)) return [];
  const titles: string[] = [];
  for (const id of readdirSync(sessionsDir)) {
    const manifest = join(sessionsDir, id, "session.json");
    if (!existsSync(manifest)) continue;
    const value = JSON.parse(readFileSync(manifest, "utf8"));
    if (typeof value.title === "string") titles.push(value.title);
  }
  return titles;
}

test("reirin ask on a configured provider keeps the prompt-derived title without a title call", async () => {
  const root = createFixtureRoot("ask");
  const provider = startProvider();
  try {
    const env = baseEnv(root, provider);
    const result = await runReirin(["ask", PROMPT], {
      cwd: root.workspace,
      env,
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    expect(provider.requests).toHaveLength(1);
    expect(provider.titleRequests).toHaveLength(0);
    expect(provider.unexpectedRequests).toEqual([]);
    expect(sessionTitles(root)).toEqual([PROMPT]);

    const list = await runReirin(["sessions", "--json"], {
      cwd: root.workspace,
      env,
      timeoutMs: 15_000,
    });
    expect(list.code).toBe(0);
    const listed = JSON.parse(list.stdout);
    expect(listed.sessions.map((session: { title: string }) => session.title)).toEqual([PROMPT]);
  } finally {
    provider.stop();
  }
});

const SKIP_TMUX = !tmuxAvailable();

function traceTmpDir(root: FixtureRoot): string {
  const dir = join(root.root, "tmp");
  mkdirSync(dir, { recursive: true });
  return dir;
}

function traceReports(root: FixtureRoot): string[] {
  return readdirSync(traceTmpDir(root))
    .filter(name => name.startsWith("reirin-trace-") && name.endsWith(".md"))
    .sort();
}

async function captureTraceReport(tui: TmuxSession, root: FixtureRoot): Promise<string> {
  const before = new Set(traceReports(root));
  await tui.sendText("/trace");
  const deadline = Date.now() + 15_000;
  while (Date.now() < deadline) {
    const fresh = traceReports(root).filter(name => !before.has(name));
    if (fresh.length > 0) {
      // The filename becomes visible between create and the content write, so
      // wait for the report's closing section before reading.
      const path = join(traceTmpDir(root), fresh[fresh.length - 1]);
      const content = readFileSync(path, "utf8");
      if (content.includes("## Transcript Timeline")) return content;
    }
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  throw new Error("trace report was not written");
}

test.skipIf(SKIP_TMUX)("tui trace report shows the derived title and no title generation", async () => {
  const root = createFixtureRoot("tui-trace");
  const provider = startProvider();
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      env: { ...baseEnv(root, provider), TMPDIR: traceTmpDir(root) },
    });
    await tui.waitForStableComposer(15000);
    await tui.sendText(PROMPT);
    await tui.waitForText("MAIN_ANSWER_OK", 20000);

    const report = await captureTraceReport(tui, root);
    expect(report).toContain("## Session Title");
    expect(report).toContain("setting: true");
    expect(report).toContain(`title: ${PROMPT}`);
    expect(report).toContain("generation: status=none");
    expect(provider.titleRequests).toHaveLength(0);
    expect(sessionTitles(root)).toEqual([PROMPT]);
  } finally {
    await tui?.kill();
    provider.stop();
  }
}, 60_000);

